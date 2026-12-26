-- ModHack: the ports, ROM hacks and PC mods of the ModHack channel's catalog (the Games folder of
-- SaberLauncherPlugins, laid out as its MODS.md says), installed as games of their own:
--   port   its release from GitHub, into Saber's library (games\<Name>), exactly as ModHack does it
--   hack   a patched copy of a ROM on this PC, in games_roms\<console>\<Name>\
--   mod    a copy of a DRM-free PC game with the mod in it, in games\<Game> - <Mod>
-- The original games are never changed. Mods that stay apart from their game (ModHack's "soft" ones)
-- are Saber's business: they're installed and switched on there.
-- Also here: Unburger's text revisions for GBA and DS, and ROM hacks made from a patch of your own.

local K = require("modkit")
local retro = require("retro")

local MAIN = "StudioSyndiCatCaius/SaberLauncherPlugins@main"
local HERE = (APP_DIR:gsub("\\", "/"))
local GAMES, ROMS = HERE .. "/games", HERE .. "/games_roms"
local CHANNEL_SAVE = HERE .. "/savedata/channels/ModHack"
local REGISTRY = CHANNEL_SAVE .. "/installed.txt"
local STAGE = HERE .. "/burner/stage/modhack"

local S = {
	name = "ModHack",
	color = "#ff7fb2",
	description = "Ports, ROM hacks and PC mods, installed as games of their own. The catalog is ModHack's, so what's installed here shows up in Saber too.",
	mods = true,
	properties = {
		{ key = "unburger", label = "Unburger's translations", type = "bool", default = true,
			hint = "Text revisions for Fire Emblem (GBA) and Chrono Trigger (DS), from unburger.dev." },
		{ key = "found", label = "Found", type = "info" },
	},
}

-- ======== catalog ========

-- The repositories ModHack reads: its sources.txt when the channel is installed.
local function repos()
	local out = {}
	for line in (K.read(HERE .. "/channels/ModHack/sources.txt") or ""):gmatch("[^\r\n]+") do
		line = K.trim((line:gsub("#.*$", ""))):gsub("^https?://github%.com/", "")
		local branch = line:match("@([%w%-%._/]+)$") or line:match("/tree/(.+)$") or "main"
		local owner, repo = line:gsub("@.*$", ""):match("^([%w%-%._]+)/([%w%-%._]+)")
		if owner then out[#out + 1] = { owner = owner, repo = (repo:gsub("%.git$", "")), branch = branch } end
	end
	if #out == 0 then
		local owner, repo, branch = MAIN:match("^(.-)/(.-)@(.+)$")
		out[1] = { owner = owner, repo = repo, branch = branch }
	end
	return out
end

local function raw_url(src, path)
	return "https://raw.githubusercontent.com/" .. src.owner .. "/" .. src.repo .. "/" .. src.branch .. "/"
		.. path:gsub("[^/]+", Url_Encode)
end

local TREE_MINUTES = 15

local function read_tree(src, fresh)
	local name = "tree-" .. src.owner .. "-" .. src.repo .. "-" .. src.branch:gsub("/", "-") .. ".json"
	local stamp, old = (Cache_Read(name) or ""):match("^(%d+)\n(.*)$")
	if old and not fresh and os.time() - tonumber(stamp) < TREE_MINUTES * 60 then
		local j = Json_Decode(old)
		if j and j.tree then return j.tree end
	end
	local body, status = Http_Get("https://api.github.com/repos/" .. src.owner .. "/" .. src.repo .. "/git/trees/" .. src.branch .. "?recursive=1")
	local j = body and status == 200 and Json_Decode(body)
	if j and j.tree then
		Cache_Write(name, os.time() .. "\n" .. body)
		return j.tree
	end
	Log("couldn't refresh " .. src.owner .. "/" .. src.repo .. " (" .. tostring(status) .. ")" .. (old and ", using the last catalog" or ""))
	j = old and Json_Decode(old)
	return j and j.tree or nil
end

-- A small catalog file, kept under its git hash: a changed file has another one.
local function file_text(src, f)
	local name = "file-" .. f.sha .. ".txt"
	local text = Cache_Read(name)
	if not text then
		text = K.get(raw_url(src, f.path))
		Cache_Write(name, text)
	end
	return text
end

-- The facts an install.lua returns, read without letting it touch anything.
local SAFE = { "string", "table", "math", "utf8", "pairs", "ipairs", "next", "select", "type", "tostring", "tonumber",
	"assert", "error", "pcall", "setmetatable", "getmetatable" }
local function script_facts(text)
	local env = {}
	for _, k in ipairs(SAFE) do env[k] = _G[k] end
	local fn = load(text, "=install.lua", "t", env)
	local ok, t = pcall(fn or error)
	if not ok or type(t) ~= "table" then return {} end
	local out = {}
	for k, v in pairs(t) do
		if k == "description" and type(v) == "table" then v = table.concat(v, "\n") end
		if type(v) == "number" then v = string.format("%d", v) end
		if type(k) == "string" and type(v) == "string" and v ~= "" then out[k] = v end
	end
	return out
end

local IMAGES = { png = true, jpg = true, jpeg = true, webp = true }
local KINDS = { port = "port", hard = "mod" } -- a hard mod of a console game is a "hack"

-- -> items, games by key (lower case)
local function read_catalog(fresh)
	local items, games, any = {}, {}, false
	for _, src in ipairs(repos()) do
		local tree = read_tree(src, fresh)
		any = any or tree ~= nil
		local mods = {}
		for _, e in ipairs(tree or {}) do
			local plat, folder, rest = (e.type == "blob" and e.path or ""):match("^Games/([^/]+)/([^/]+)/(.+)$")
			if plat and not plat:match("^[_%.]") and not folder:match("^[_%.]") then
				local gkey = plat:lower() .. "/" .. folder
				local g = games[gkey:lower()]
				if not g then
					g = { key = gkey, platform = plat:lower(), name = folder, src = src, files = {} }
					games[gkey:lower()] = g
				end
				local f = { path = e.path, sha = e.sha, rel = rest }
				local kind, mfolder, rel = rest:match("^[Mm][Oo][Dd][Ss]/([^/]+)/([^/]+)/(.+)$")
				if not rest:find("/") then
					g.files[rest:lower()] = f
				elseif kind and KINDS[kind:lower()] and not mfolder:match("^[_%.]") then
					f.rel = rel
					local key = gkey .. "/" .. kind:lower() .. "/" .. mfolder
					if not mods[key] then
						mods[key] = { key = key, folder = mfolder, type = kind:lower(), game = g, src = src, files = {} }
					end
					table.insert(mods[key].files, f)
				end
			end
		end
		for key, m in pairs(mods) do
			if not items[key] then items[key] = m end
		end
	end
	if not any then error("Couldn't read ModHack's catalog. Is this PC online?", 0) end

	local function game_facts(g)
		if g.ids then return end
		g.ids, g.id_list = {}, {}
		local ini = g.files["game.ini"] and K.ini_parse(file_text(g.src, g.files["game.ini"])) or {}
		g.name, g.image = ini.name or g.name, ini.image
		for line in (g.files["gameids.txt"] and file_text(g.src, g.files["gameids.txt"]) or ""):gmatch("[^\r\n]+") do
			line = K.trim(line)
			if line ~= "" and line:sub(1, 1) ~= "#" then g.id_list[#g.id_list + 1] = line end
		end
	end

	local out = {}
	for _, m in pairs(items) do
		local facts, shas, art = {}, {}, nil
		for _, f in ipairs(m.files) do
			shas[#shas + 1] = f.rel .. "=" .. f.sha
			local low = f.rel:lower()
			if low == "install.lua" then
				m.script = f
				for k, v in pairs(script_facts(file_text(m.src, f))) do facts[k] = facts[k] or v end
			elseif low == "mod.ini" then
				for k, v in pairs(K.ini_parse(file_text(m.src, f))) do if v ~= "" then facts[k] = v end end
			end
			local rank = ({ box = 1, cover = 2, thumbnail = 3, preview = 4 })[K.stem_of(low)]
			if rank and IMAGES[K.ext_of(low)] and (not art or rank < art.rank) then art = { rank = rank, path = f.path } end
		end
		-- one without a name is still being made
		if facts.name then
			game_facts(m.game)
			table.sort(shas)
			m.sig = table.concat(shas, ";")
			m.facts = facts
			m.kind = (m.type == "hard" and m.game.platform ~= "pc") and "hack" or KINDS[m.type]
			m.art = art and raw_url(m.src, art.path) or (facts.image or ""):match("^https?://.+") or m.game.image
			m.uses = { m.game }
			for need in (m.type == "port" and facts.requires or ""):gmatch("[^,]+") do
				need = K.trim(need)
				local g = games[need:lower()]
				if g then game_facts(g) end
				m.uses[#m.uses + 1] = g or { name = need, unknown = true }
			end
			out[#out + 1] = m
		end
	end
	return out
end

-- Unburger's patches for cartridge games. Their names and pages rarely change, the downloads do.
local UNBURGER = {
	["fire-emblem-6-the-binding-blade"] = { platform = "gba", art = "Fire Emblem - Fuuin no Tsurugi (Japan)",
		ids = { "Fire Emblem - Fuuin no Tsurugi (Japan)", "Fire Emblem - The Binding Blade", "Fire Emblem 6" } },
	["fire-emblem-7-the-blazing-blade"] = { platform = "gba", art = "Fire Emblem (USA, Australia)",
		ids = { "Fire Emblem (USA, Australia)", "Fire Emblem (USA)", "Fire Emblem - The Blazing Blade", "Fire Emblem 7" } },
	["fire-emblem-8-the-sacred-stones"] = { platform = "gba", art = "Fire Emblem - The Sacred Stones (USA, Australia)",
		ids = { "Fire Emblem - The Sacred Stones (USA, Australia)", "Fire Emblem - The Sacred Stones (USA)", "Fire Emblem 8" } },
	["chrono-trigger-kajar-retranslation-ds-port"] = { platform = "nds", art = "Chrono Trigger (USA) (En,Fr)",
		ids = { "Chrono Trigger (USA) (En,Fr)", "Chrono Trigger (USA)", "Chrono Trigger DS" } },
}

local function read_unburger(fresh)
	local stamp, old = (Cache_Read("unburger.json") or ""):match("^(%d+)\n(.*)$")
	local text = old
	if not old or fresh or os.time() - tonumber(stamp) > 86400 then
		local page, status = Http_Get("https://unburger.dev/")
		local data = page and status == 200 and page:match("__INJECTED_DATA__%s*=%s*(%b{})")
		local j = data and Json_Decode(data)
		if j and type(j.mods) == "table" then
			local keep = {}
			for _, m in ipairs(j.mods) do if UNBURGER[m.slug or ""] then keep[#keep + 1] = m end end
			text = Json_Encode({ mods = keep })
			Cache_Write("unburger.json", os.time() .. "\n" .. text)
		else
			Log("couldn't read unburger.dev (" .. tostring(status) .. ")")
		end
	end
	local out = {}
	for _, m in ipairs((Json_Decode(text or "") or {}).mods or {}) do
		local u = UNBURGER[m.slug]
		local d = type(m.downloads) == "table" and m.downloads[1]
		if u and d and tostring(d.url):match("^https://") then
			local title = tostring(m.title)
			local game = { key = "unburger/" .. m.slug, platform = u.platform, name = u.ids[1]:gsub("%s*%(.*$", ""), id_list = u.ids }
			out[#out + 1] = {
				key = "unburger/" .. m.slug, folder = title .. " (Unburger)", type = "hard", kind = "hack", game = game, uses = { game },
				files = {}, sig = tostring(m.version or "") .. " " .. d.url,
				art = retro.thumb_url(u.platform, u.art, "Named_Boxarts"),
				facts = { name = title .. " (Unburger)", author = "rsc-pl", version = m.version and tostring(m.version) or nil,
					description = type(m.description) == "string" and m.description or nil,
					homepage = "https://unburger.dev/", url = d.url },
			}
		end
	end
	return out
end

-- ======== the games on this PC ========

local function plain(s) return ((s or ""):lower():gsub("[^%w]", "")) end

-- The names a catalog game goes by: as they are, and with only their letters and digits.
local function names_of(g)
	if g.names then return g.names end
	g.names = {}
	local function add(s)
		g.names[s:lower()] = true
		if plain(s) ~= "" then g.names["=" .. plain(s)] = true end
	end
	for _, id in ipairs(g.id_list or {}) do
		add(id)
		if g.platform ~= "pc" then g.names["=" .. plain(retro.clean_title(id))] = true end
	end
	if g.platform ~= "pc" then add(g.name) end
	return g.names
end

local function matches(g, e)
	local pc = e.platform == "pc" or e.platform == "steam" or e.platform == ""
	if g.unknown or (g.platform == "pc") ~= pc or (not pc and g.platform ~= e.platform) then return false end
	local names = names_of(g)
	local tries = { e.title, e.label }
	if pc then
		if #e.roms > 0 then return false end
		tries[#tries + 1] = K.base_of(e.path)
		if e.exe ~= "" then
			tries[#tries + 1] = K.base_of(e.exe)
			tries[#tries + 1] = K.stem_of(K.base_of(e.exe))
		end
	else
		tries[#tries + 1] = retro.stem(e.roms[1] or e.path)
		tries[#tries + 1] = retro.clean_title(tries[#tries])
	end
	for _, t in ipairs(tries) do
		if t ~= "" and (names[t:lower()] or names["=" .. plain(t)]) then return true end
	end
	return false
end

local function owned(g, library)
	local out = {}
	for _, e in ipairs(library) do if matches(g, e) then out[#out + 1] = e end end
	return out
end

-- Can the Burner copy this PC game and have it run?
local function copyable(e)
	return e.platform ~= "steam" and e.path ~= "" and (e.drm == "free" or e.drm == "optional" or e.source == "saber")
end

local function pick_owned(m, library)
	local list = owned(m.game, library)
	if m.kind == "mod" then
		local free = {}
		for _, e in ipairs(list) do if copyable(e) then free[#free + 1] = e end end
		return free, #list > 0
	end
	return list, false
end

-- "+Name" on this PC, "-Name" missing, "?Name" can't be told
local function needs_of(m, library)
	local out = {}
	for i, g in ipairs(m.uses) do
		local name = (g.name:gsub(";", ","))
		if g.unknown then out[#out + 1] = "?" .. name
		elseif i == 1 and m.kind == "mod" then
			local free, protected = pick_owned(m, library)
			out[#out + 1] = (#free > 0 and "+" or "-") .. name .. ((#free == 0 and protected) and " without DRM (yours needs Steam)" or "")
		else
			out[#out + 1] = (#owned(g, library) > 0 and "+" or "-") .. name
		end
	end
	return table.concat(out, ";")
end

-- ======== what's installed ========

local REG_FIELDS = { "sig", "type", "target", "copy", "title", "name", "made_dir", "tag" }

-- ModHack's own list in Saber, which both keep.
local function read_registry()
	local reg = {}
	for line in (K.read(REGISTRY) or ""):gmatch("[^\r\n]+") do
		local parts = {}
		for f in (line .. "\t"):gmatch("([^\t]*)\t") do parts[#parts + 1] = f end
		if parts[1] ~= "" then
			local r = {}
			for i, k in ipairs(REG_FIELDS) do r[k] = parts[i + 1] or "" end
			reg[parts[1]] = r
		end
	end
	return reg
end

local function write_registry(key, row)
	local reg = read_registry()
	reg[key] = row
	local keys, out = {}, {}
	for k in pairs(reg) do keys[#keys + 1] = k end
	table.sort(keys)
	for _, k in ipairs(keys) do
		local cols = { k }
		for _, f in ipairs(REG_FIELDS) do cols[#cols + 1] = ((reg[k][f] or ""):gsub("[\t\r\n]", " ")) end
		out[#out + 1] = table.concat(cols, "\t")
	end
	K.write(REGISTRY, table.concat(out, "\n") .. "\n")
end

-- _Saber/modhack.ini in a game's folder: what the Burner installed there (key, sig, tag, kind...)
local function installed()
	local out = {}
	local function look(dir)
		local t = K.ini_parse(K.read(dir .. "/_Saber/modhack.ini"))
		if t.key then
			t.dir = dir
			out[t.key] = t
		end
	end
	for _, n in ipairs(List_Dirs(GAMES)) do look(GAMES .. "/" .. n) end
	for _, p in ipairs(List_Dirs(ROMS)) do
		for _, n in ipairs(List_Dirs(ROMS .. "/" .. p)) do look(ROMS .. "/" .. p .. "/" .. n) end
	end
	-- ports ModHack installed from Saber
	for key, r in pairs(read_registry()) do
		if not out[key] and r.type == "port" and r.target ~= "" and Dir_Exists(r.target) then
			out[key] = { key = key, sig = r.sig, tag = r.tag, kind = "port", dir = (r.target:gsub("\\", "/")) }
		end
	end
	return out
end

-- An installed one as a game: where it is and how it starts, from its saber.ini.
local function fill_installed(g, i)
	local s = K.ini_parse(K.read(i.dir .. "/_Saber/saber.ini"))
	local function art(name, default)
		local p = i.dir .. "/_Saber/" .. ((name and name ~= "") and name or default)
		return File_Exists(p) and K.win(p) or nil
	end
	if s.rom and s.rom ~= "" then
		g.roms = { K.win(i.dir .. "/" .. s.rom) }
	else
		g.path, g.exe, g.args, g.drm = K.win(i.dir), s.exe, s.args, "free"
	end
	g.cover = art(s.box, "box.png") or g.cover
	g.logo = art(s.logo, "logo.png")
	g.tags = s.tags
	return g
end

-- A newer release than the installed one? GitHub is asked twice a day at most.
local function newer_release(m, tag)
	if not m.facts.github or not m.facts.asset or not tag or tag == "" then return false end
	local name = "release-" .. m.facts.github:gsub("/", "-") .. ".txt"
	local stamp, latest = (Cache_Read(name) or ""):match("^(%d+)\n(.*)$")
	if not stamp or os.time() - tonumber(stamp) > 43200 then
		local a = K.github_release(m.facts.github, m.facts.asset)
		latest = a and a.tag or latest or ""
		Cache_Write(name, os.time() .. "\n" .. latest)
	end
	return latest ~= "" and latest ~= tag
end

local PORT_NOTE = "A port still needs the original game%s on the PC it's played on."

local function item_game(m, library, here)
	local f = m.facts
	local g = {
		id = m.key, title = f.name, kind = m.kind, platform = m.game.platform,
		author = f.author, version = f.version, homepage = f.homepage, description = f.description,
		cover = m.art, download = f.size, needs = needs_of(m, library),
	}
	local i = here[m.key]
	if i then
		fill_installed(g, i)
		g.update = i.sig ~= m.sig or newer_release(m, i.tag)
		if m.kind == "port" then g.note = PORT_NOTE:format(#m.uses > 1 and "s" or "") end
	end
	return g
end

function S.list(self, how)
	local fresh = how == "refresh"
	local library, here = Library(), installed()
	local out, ok, err, count = {}, nil, nil, {}
	local function add(list)
		for _, m in ipairs(list) do
			out[#out + 1] = item_game(m, library, here)
			count[m.kind] = (count[m.kind] or 0) + 1
			here[m.key] = nil
		end
	end
	Status("Reading the catalog")
	ok, err = pcall(function()
		local list, names = read_catalog(fresh), {}
		for _, m in ipairs(list) do names[m.facts.name] = (names[m.facts.name] or 0) + 1 end
		add(list)
		-- one mod for several games ("RE:Enhance")
		for i, m in ipairs(list) do
			if names[m.facts.name] > 1 then out[i].title = m.facts.name .. " - " .. m.game.name end
		end
	end)
	if Prop("unburger") ~= "0" then add(read_unburger(fresh)) end
	-- installed, but in no catalog: hacks from patches of your own, or ones taken out since
	for key, i in pairs(here) do
		local s = K.ini_parse(K.read(i.dir .. "/_Saber/saber.ini"))
		out[#out + 1] = fill_installed({ id = key, title = s.title or K.base_of(i.dir), kind = i.kind or "hack",
			platform = (s.platform and s.platform ~= "") and s.platform or "pc",
			description = key:match("^own/") and "Made with a patch of your own." or nil }, i)
	end
	Status("")
	if not ok and #out == 0 then error(err, 0) end
	if not ok then Log("error: " .. tostring(err)) end
	Prop_Set("found", string.format("%d ports, %d ROM hacks, %d PC mods", count.port or 0, count.hack or 0, count.mod or 0))
	return out
end

-- ======== installing ========

-- The item a listed game stands for.
local function find_item(id)
	for _, list in ipairs({ id:match("^unburger/") and read_unburger() or read_catalog() }) do
		for _, m in ipairs(list) do if m.key == id then return m end end
	end
	error("It isn't in the catalog any more. Refresh the list.", 0)
end

local function stage_clear()
	if Exists(STAGE) then K.remove(STAGE) end
end

-- Its catalog files into STAGE/repo.
local function fetch_repo(m)
	for i, f in ipairs(m.files) do
		Phase("Getting the installer (" .. i .. " of " .. #m.files .. ")")
		local ok, err = Fetch_File(raw_url(m.src, f.path), STAGE .. "/repo/" .. f.rel)
		if not ok then error(err, 0) end
	end
end

-- The release (or link) a mod names, into the download folder and unpacked to STAGE/files.
-- -> the file, its release tag
local function fetch_download(m)
	local f = m.facts
	local url, name, size, tag = f.url, nil, nil, nil
	if f.github and f.asset then
		Phase("Asking GitHub for the latest release")
		local a, err = K.github_release(f.github, f.asset)
		if a then url, name, size, tag = a.url, a.name, tonumber(a.size), a.tag
		elseif not url or url == "" then error(err, 0) end
	end
	if not url or url == "" then return nil end
	name = K.clean_name(name or f.file or url:gsub("[?#].*$", ""):match("([^/]+)$") or "download")
	-- the archive, its contents, and the installed files for a moment
	if size and Disk_Free() < size * 3 then
		error(string.format("Not enough space: this needs about %.1f GB free while it installs.", size * 3 / 1024 ^ 3), 0)
	end
	local path, err = Http_Download(url, name, size or 0, "Downloading")
	if not path then error(err, 0) end
	if K.is_page(path) then
		File_Delete(name)
		error("The site sent a web page instead of the file. Its web page may help.", 0)
	end
	Phase("Unpacking")
	local ok, why = Unpack(path, STAGE .. "/files")
	if not ok then
		if why ~= "not an archive" then error("Couldn't unpack " .. name .. ": " .. why, 0) end
		K.copy(path, STAGE .. "/files/" .. name)
	end
	return path, tag, name
end

local function load_script(m)
	if not m.script then return nil end
	local fn, err = loadfile(STAGE .. "/repo/" .. m.script.rel)
	if not fn then error("Its install script doesn't load: " .. err, 0) end
	local t = fn()
	return type(t) == "table" and t or nil
end

-- What the scripts expect of Saber beyond the context.
local function script_globals()
	SAVE_DIR = STAGE .. "/save" -- KMRP keeps an installer there to undo itself; a copy is just deleted
	GAMES_DIR = GAMES
end

-- Where a library game's files are. -> its program (or folder), the folder
local function place_of(e)
	if #e.roms > 0 then return K.win(e.roms[1]), K.dir_of(K.win(e.roms[1])) end
	if e.exe ~= "" then
		local p = K.win(e.exe:match("^%a:[/\\]") and e.exe or (e.path .. "\\" .. e.exe))
		return p, K.dir_of(p)
	end
	return K.win(e.path), K.win(e.path)
end

-- the new folder this install made: deleted again when it doesn't get to the end
local made_dir

-- A free folder for the item: the one it's in already, else its name, else "its name (2)"...
local function home_for(parent, name, key, here)
	made_dir = nil
	if here[key] then return here[key].dir end
	local dir, n = parent .. "/" .. name, 2
	while Exists(dir) do
		dir = parent .. "/" .. name .. " (" .. n .. ")"
		n = n + 1
	end
	made_dir = dir
	return dir
end

-- The folder ModHack in Saber looks for a port in: its name without what file names can't have.
local function port_folder(name)
	return (name:gsub('[<>:"/\\|%?%*%c]', ""):gsub("^%s+", ""):gsub("[%s%.]+$", ""))
end

local function save_art(sdir, art)
	if not art or art == "" then return end
	local ext = K.ext_of(art)
	if not IMAGES[ext] then ext = "png" end
	local to = sdir .. "/box." .. ext
	local ok, err
	if art:match("^https?://") then ok, err = Fetch_File(art, to) else ok, err = Copy_Path(art, to) end
	if not ok then
		Log("no cover: " .. tostring(err))
		return nil
	end
	return "box." .. ext
end

local function mark(dir, m, tag, base)
	K.write(dir .. "/_Saber/modhack.ini", table.concat({
		"; Installed by Saber Burner (Ports & Mods)", "key=" .. m.key, "kind=" .. m.kind, "sig=" .. m.sig,
		"tag=" .. (tag or ""), "base=" .. (base or ""), "",
	}, "\r\n"))
end

local function install_port(m, library, here)
	local dir = home_for(GAMES, port_folder(m.facts.name), m.key, here)
	local sdir = dir .. "/_Saber"
	fetch_repo(m)
	local download, tag, file = fetch_download(m)
	local script = load_script(m)

	Phase("Putting the files in place")
	if download then K.place(STAGE .. "/files", dir) end
	local art = {}
	local ART = { box = "box", cover = "box", logo = "logo", thumbnail = "thumb", preview = "thumb" }
	for _, f in ipairs(m.files) do
		local low = f.rel:lower()
		local kind = not low:find("/") and IMAGES[K.ext_of(low)] and ART[K.stem_of(low)]
		local to
		if low == "app.lua" then to = sdir .. "/app.lua"
		elseif kind then
			art[kind] = kind .. "." .. K.ext_of(low)
			to = sdir .. "/" .. art[kind]
		elseif low ~= "mod.ini" and low ~= "install.lua" and low ~= "readme.md" then to = dir .. "/" .. f.rel end
		if to then K.copy(STAGE .. "/repo/" .. f.rel, to) end
	end
	-- the catalog's cover, else the one the port comes with
	if not art.box then
		for _, n in ipairs(List_Dir(dir)) do
			local stem = K.stem_of(n):lower()
			if (stem == "box" or stem == "cover") and IMAGES[K.ext_of(n)] then
				art.box = "box." .. K.ext_of(n)
				K.copy(dir .. "/" .. n, sdir .. "/" .. art.box)
				break
			end
		end
	end
	art.box, art.logo = art.box or art.thumb, art.logo or art.thumb

	local ini = sdir .. "/saber.ini"
	if not Exists(ini) then K.write(ini, "[game]\r\ntitle=" .. m.facts.name .. "\r\ntags=port\r\n") end
	for _, k in ipairs({ "exe", "args", "workdir" }) do K.ini_set(ini, k, m.facts[k] or "") end
	K.ini_set(ini, "console", m.facts.console == "show" and "show" or "hide")
	if art.box then K.ini_set(ini, "box", art.box) end
	if art.logo then K.ini_set(ini, "logo", art.logo) end

	-- where its games are, for its app.lua and install.lua
	local sources, lines = {}, { "; The games " .. m.facts.name .. " uses, where they were when it was installed" }
	for _, g in ipairs(m.uses) do
		local e = not g.unknown and owned(g, library)[1]
		if e then
			local path, folder = place_of(e)
			sources[#sources + 1] = { key = g.key, name = g.name, title = e.title, path = path, dir = folder }
			for _, l in ipairs({ "[" .. g.key .. "]", "name=" .. g.name, "path=" .. path, "dir=" .. folder }) do lines[#lines + 1] = l end
		end
	end
	K.write(sdir .. "/sources.ini", table.concat(lines, "\r\n") .. "\r\n")
	-- marked before its script: that one may be told "Later", or cancelled, with the port in place
	local exe = m.facts.exe
	if exe and not Exists(dir .. "/" .. exe) then error(exe .. " isn't in the download: the port may have changed. See its web page.", 0) end
	mark(dir, m, tag)
	made_dir = nil
	write_registry(m.key, { sig = m.sig, type = "port", target = dir, copy = "", title = m.facts.name, name = m.facts.name, tag = tag })
	if file then File_Delete(file) end
	if script and script.install then
		Phase("Finishing up")
		script.install(K.context({ mod = { name = m.facts.name, type = "port", key = m.key }, repo = STAGE .. "/repo",
			files = STAGE .. "/files", download = download, mod_dir = dir, sources = sources }))
	end
end

-- A copy of a DRM-free PC game with the mod in it.
local function install_mod(m, library, here)
	local base = pick_owned(m, library)
	if #base == 0 then error(m.facts.name .. " needs " .. m.game.name .. " without DRM on this PC (from GOG, for one).", 0) end
	local e = base[1]
	if #base > 1 and not here[m.key] then
		local list = {}
		for i, b in ipairs(base) do list[i] = b.title .. "\t" .. b.path end
		local i = Ask("Which copy of " .. m.game.name .. " should it go into? The original isn't changed.", list)
		if not i then error("Cancelled", 0) end
		e = base[i]
	end
	local dir = home_for(GAMES, K.clean_name(m.game.name .. " - " .. m.folder), m.key, here)
	local again = here[m.key] ~= nil
	local bytes = tonumber(e.bytes) or 0
	if not again and bytes > 0 and Disk_Free() < bytes + (tonumber(m.facts.size) or 0) * 3 then
		error(string.format("Not enough space: a copy of %s takes %.1f GB.", e.title, bytes / 1024 ^ 3), 0)
	end
	fetch_repo(m)
	local download, tag, file = fetch_download(m)
	local sdir = dir .. "/_Saber"
	if not again then
		Phase("Copying " .. e.title)
		K.copy(e.path, dir)
		for _, n in ipairs({ "/modhack.ini", "/records.ini" }) do if Exists(sdir .. n) then os.remove(sdir .. n) end end
		if not Exists(sdir .. "/saber.ini") then K.write(sdir .. "/saber.ini", "[game]\r\n") end
		local exe = K.win(e.exe)
		if exe:lower():sub(1, #e.path + 1) == e.path:lower() .. "\\" then exe = exe:sub(#e.path + 2) end
		for _, kv in ipairs({ { "title", m.game.name .. " - " .. m.folder }, { "exe", exe }, { "args", e.args }, { "tags", "modded" } }) do
			K.ini_set(sdir .. "/saber.ini", kv[1], kv[2])
		end
		local box = save_art(sdir, m.art or e.cover)
		if box then K.ini_set(sdir .. "/saber.ini", "box", box) end
	end
	local script = load_script(m)
	if script and script.install then
		Phase("Installing the mod")
		script.install(K.context({ mod = { name = m.facts.name, type = "hard", key = m.key }, repo = STAGE .. "/repo",
			files = STAGE .. "/files", download = download, mod_dir = nil,
			game = { title = m.game.name, platform = "", kind = "pc", root = dir, saber = sdir, serial = "", crc = "" } }))
	elseif download then
		K.place(STAGE .. "/files", dir)
	else
		error("The catalog doesn't say how to install it.", 0)
	end
	mark(dir, m, tag, e.path)
	write_registry(m.key, { sig = m.sig, type = "hard", target = dir, copy = "1", title = m.game.name .. " - " .. m.folder, name = m.facts.name, tag = tag })
	if file then File_Delete(file) end
end

-- The ROM itself: unpacked first when it's zipped.
local function rom_file(e, platform, n)
	local path = e.roms and e.roms[1] or e.path
	local ext = K.ext_of(path)
	if ext == "zip" or ext == "7z" or ext == "rar" then
		local to = STAGE .. "/rom" .. n
		local ok, err = Unpack(path, to)
		if not ok then error("Couldn't unpack " .. K.base_of(path) .. ": " .. err, 0) end
		local biggest, size
		for _, rel in ipairs(K.walk(to)) do
			local s = K.size(to .. "/" .. rel) or 0
			if (retro.ext_platform[K.ext_of(rel)] == platform or retro.rom_exts[K.ext_of(rel)]) and s > (size or 0) then
				biggest, size = rel, s
			end
		end
		if not biggest then error("There's no ROM in " .. K.base_of(path) .. ".", 0) end
		return to .. "/" .. biggest
	end
	if ext == "cue" or ext == "m3u" or ext == "gdi" or ext == "chd" or ext == "rvz" or ext == "cso" then
		error("Patches go into the ROM itself, and yours is a ." .. ext .. " disc image.", 0)
	end
	return path
end

-- games_roms\gba, or the folder this console already has there ("gamecube")
local function console_dir(platform)
	for _, n in ipairs(List_Dirs(ROMS)) do
		if retro.platform_from_folder(n) == platform then return ROMS .. "/" .. n end
	end
	return ROMS .. "/" .. platform
end

-- A patched copy of a ROM. bases: games to try, the first one the patch fits is used.
local function install_hack(m, bases, here, patches)
	if #bases == 0 then error(m.facts.name .. " needs " .. m.game.name .. " on this PC, or pick its ROM file.", 0) end
	local dir = home_for(console_dir(m.game.platform), K.clean_name(m.facts.name), m.key, here)
	if m.src then fetch_repo(m) end
	local download, tag, file
	if not patches then download, tag, file = fetch_download(m) end
	local script = load_script(m)
	local again = here[m.key] ~= nil
	local sdir, why, done, cover = dir .. "/_Saber", nil, nil, nil
	-- built next to the old one: a failed update leaves that as it was
	local work = STAGE .. "/game"
	local wsaber = work .. "/_Saber"

	if not script then
		if not patches then
			patches = K.context({ files = STAGE .. "/files" }).patches()
			if #patches == 0 and m.src then patches = K.context({ files = STAGE .. "/repo" }).patches() end
			if #patches == 0 then error("There's no patch in the download (.ips, .bps or .ups).", 0) end
			if #patches > 1 then
				local list = {}
				for i, p in ipairs(patches) do list[i] = K.base_of(p) end
				local i = Ask(m.facts.name .. " comes with " .. #patches .. " patches. Which one?", list)
				if not i then error("Cancelled", 0) end
				patches = { patches[i] }
			end
		end
	end
	for n, e in ipairs(bases) do
		if done then break end
		local ok, err = pcall(function()
			Phase("Patching " .. e.title)
			local rom = rom_file(e, m.game.platform, n)
			local name = K.clean_name(m.facts.name) .. "." .. K.ext_of(rom)
			local out = work .. "/" .. name
			if Exists(work) then K.remove(work) end
			K.write(wsaber .. "/saber.ini", "[game]\r\ntitle=" .. m.facts.name .. "\r\ntags=romhack\r\nplatform=" .. m.game.platform ..
				"\r\nrom=" .. name .. "\r\n")
			if script and script.install then
				K.copy(rom, out)
				script.install(K.context({ mod = { name = m.facts.name, type = "hard", key = m.key }, repo = STAGE .. "/repo",
					files = STAGE .. "/files", download = download,
					game = { title = e.title, platform = m.game.platform, kind = "rom", root = work, saber = wsaber, rom = out, file = K.stem_of(name), serial = "", crc = "" } }))
			else
				local from = rom
				for _, p in ipairs(patches) do
					local p_ok, p_err = Patch_File(from, p, out)
					if not p_ok then error(p_err, 0) end
					from = out
				end
			end
			done, cover = name, e.cover
		end)
		if not ok then
			why = tostring(err)
			if why:find("Cancelled", 1, true) then error(why, 0) end
		end
	end
	if not done then
		if why and why:find("different ROM", 1, true) then
			why = "Your copy of " .. (m.game.name ~= "" and m.game.name or bases[#bases].title) .. " is another version than this patch was made for."
		end
		error(why, 0)
	end
	local has_box = false
	for ext in pairs(IMAGES) do
		if Exists(wsaber .. "/box." .. ext) then
			has_box = true
			K.ini_set(wsaber .. "/saber.ini", "box", "box." .. ext)
		end
	end
	if not has_box then
		local box = save_art(wsaber, m.art or cover)
		if box then K.ini_set(wsaber .. "/saber.ini", "box", box) end
	end
	mark(work, m, tag, bases[1].title)
	Phase("Putting it in place")
	if again then
		-- saves some emulators keep next to the ROM stay
		K.place(work, dir, true)
	else
		if not Make_Dir(K.dir_of(dir)) then error("Couldn't make " .. K.win(dir), 0) end
		if not os.rename(work, dir) then K.copy(work, dir) end
	end
	if file then File_Delete(file) end
end

function S.install(self, game)
	local library, here = Library(), installed()
	script_globals()
	stage_clear()
	Make_Dir(STAGE)
	local ok, err = pcall(function()
		if game.id:match("^own/") and #game.patches > 0 then
			local m = { key = game.id, kind = "hack", type = "hard", files = {}, sig = "", facts = { name = game.title },
				game = { name = "", platform = game.platform }, art = game.cover ~= "" and game.cover or nil }
			return install_hack(m, { { title = K.stem_of(K.base_of(game.path)), roms = { game.path } } }, here, game.patches)
		end
		local m = find_item(game.id)
		if m.kind == "port" then return install_port(m, library, here) end
		if m.kind == "mod" then return install_mod(m, library, here) end
		-- a ROM the user picked, else the ones that go by the game's name
		local bases = owned(m.game, library)
		if game.path ~= "" then bases = { { title = K.stem_of(K.base_of(game.path)), roms = { game.path } } } end
		install_hack(m, bases, here)
	end)
	pcall(stage_clear)
	if not ok then
		if made_dir and Exists(made_dir) then Remove_Dir(made_dir) end -- half a game is no use
		error(err, 0)
	end
end

function S.remove(self, game)
	local i = installed()[game.id]
	if i then
		Phase("Deleting its folder")
		K.remove(i.dir)
	end
	if read_registry()[game.id] then write_registry(game.id, nil) end
end

return S
