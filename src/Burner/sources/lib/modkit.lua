-- What ModHack's install scripts (install.lua, MODS.md in SaberLauncherPlugins) are given, on the
-- Burner's own file functions. Runs on a worker thread, so everything simply waits.
--   local K = require("modkit")

local K = {}

function K.win(p) return (p:gsub("/", "\\"):gsub("\\+$", "")) end
function K.dir_of(p) return (p:gsub("[/\\][^/\\]*$", "")) end
function K.base_of(p) return p:match("([^/\\]+)[/\\]*$") or p end
function K.ext_of(p) return (p:match("%.([%w]+)$") or ""):lower() end
function K.stem_of(p) return p:match("^(.*)%.[%w]+$") or p end
function K.trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

-- safe as a file or folder name
function K.clean_name(s)
	return ((s or ""):gsub(":%s", " - "):gsub('[<>:"/\\|%?%*%c]', ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("[%s%.]+$", ""))
end

local function must(ok, err)
	if not ok then error(tostring(err), 0) end
	return ok
end

function K.read(path)
	local f = io.open(path, "rb")
	if not f then return nil end
	local s = f:read("a")
	f:close()
	return s
end

function K.write(path, data)
	must(Make_Dir(K.dir_of(path)))
	local f = must(io.open(path, "wb"))
	must(f:write(data))
	f:close()
	return true
end

function K.size(path)
	local f = io.open(path, "rb")
	if not f then return nil end
	local n = f:seek("end")
	f:close()
	return n
end

function K.is_dir(path) return Dir_Exists(path) end

function K.walk(dir, out, prefix)
	out, prefix = out or {}, prefix or ""
	for _, n in ipairs(List_Dir(dir)) do out[#out + 1] = prefix .. n end
	for _, n in ipairs(List_Dirs(dir)) do K.walk(dir .. "/" .. n, out, prefix .. n .. "/") end
	return out
end

function K.copy(from, to) return must(Copy_Path(from, to)) end

function K.remove(path)
	if K.is_dir(path) then return must(Remove_Dir(path)) end
	if Exists(path) then must(os.remove(path)) end
	return true
end

-- key = value lines; a repeated description goes on
function K.ini_parse(text)
	local t = {}
	for line in (text or ""):gsub("^\239\187\191", ""):gmatch("[^\r\n]+") do
		local k, v = line:match("^%s*([%w_%.%-]+)%s*=%s*(.-)%s*$")
		if k and not line:match("^%s*[;#%[]") then
			k, v = k:lower(), v:match('^"(.*)"$') or v
			if t[k] and k == "description" then t[k] = t[k] .. "\n" .. v else t[k] = v end
		end
	end
	return t
end

function K.ini_set(path, key, value)
	local out, done = {}, false
	for line in ((K.read(path) or "") .. "\n"):gmatch("(.-)\r?\n") do
		local k = line:match("^%s*([%w_%.%-]+)%s*=")
		if k and k:lower() == key:lower() then
			if not done then out[#out + 1] = key .. "=" .. value end
			done = true
		else
			out[#out + 1] = line
		end
	end
	while #out > 0 and out[#out] == "" do out[#out] = nil end
	if not done then out[#out + 1] = key .. "=" .. value end
	return K.write(path, table.concat(out, "\r\n") .. "\r\n")
end

function K.get(url, headers)
	local body, status = Http_Get(url, headers)
	if not body or status ~= 200 then
		error("Couldn't read " .. (url:match("^https?://([^/]+)") or url) .. " (" .. tostring(status or "no answer") .. ").", 0)
	end
	return body
end

function K.json(url, headers)
	local j = Json_Decode(K.get(url, headers))
	if not j then error((url:match("^https?://([^/]+)") or url) .. " sent something unexpected.", 0) end
	return j
end

-- A web page instead of the file (a login, a "pick a mirror" page)?
function K.is_page(path)
	local f = io.open(path, "rb")
	local head = f and f:read(256) or ""
	if f then f:close() end
	return head:match("^%s*<!") ~= nil or head:match("^%s*<[hH][tT][mM][lL]") ~= nil
end

-- The asset of a GitHub release whose name matches a Lua pattern: {url, name, size, tag}, or nil +
-- error. No tag: the latest release, else the newest one that has such a file.
function K.github_release(repo, pattern, tag)
	local base = "https://api.github.com/repos/" .. repo .. "/releases"
	local function pick(rel)
		if type(rel) ~= "table" or type(rel.assets) ~= "table" or rel.draft then return nil end
		for _, a in ipairs(rel.assets) do
			if type(a.name) == "string" and (a.name:match(pattern) or a.name:lower():match(pattern)) then
				return { url = a.browser_download_url, name = a.name, size = a.size, tag = rel.tag_name }
			end
		end
	end
	local ok, rel = pcall(K.json, base .. (tag and ("/tags/" .. tag) or "/latest"))
	local found = ok and pick(rel)
	if found then return found end
	if tag then return nil, ok and ("release " .. tag .. " of " .. repo .. " has no file for this") or rel end
	local ok2, list = pcall(K.json, base .. "?per_page=10")
	if not ok2 then return nil, list end
	for _, r in ipairs(list) do
		found = pick(r)
		if found then return found end
	end
	return nil, "no release of " .. repo .. " has a file for this"
end

-- An unpacked download into a port's folder, past the one folder it may be wrapped in. Its files
-- replace the old ones; what it doesn't have (saves, settings) stays.
function K.place(from, to, inner)
	local dirs, files = List_Dirs(from), List_Dir(from)
	if not inner and #dirs == 1 and #files == 0 then return K.place(from .. "/" .. dirs[1], to, true) end
	must(Make_Dir(to))
	for _, n in ipairs(files) do
		local a, b = from .. "/" .. n, to .. "/" .. n
		if Exists(b) then
			local ok = os.remove(b)
			if not ok then error("Couldn't replace " .. K.win(b) .. ". Is it running?", 0) end
		end
		if not os.rename(a, b) then K.copy(a, b) end
	end
	for _, n in ipairs(dirs) do
		local a, b = from .. "/" .. n, to .. "/" .. n
		if Exists(b) or not os.rename(a, b) then K.place(a, b, true) end
	end
end

-- The table install.lua's install(ctx) gets. o = { mod, repo, files, download, game, mod_dir, sources }
-- The Burner only ever changes copies, so there's nothing to back up.
function K.context(o)
	local c = {
		mod = o.mod, repo = o.repo, files = o.files, download = o.download, game = o.game,
		mod_dir = o.mod_dir, app_dir = o.mod_dir, sources = o.sources, is_copy = true,
		read = K.read, write = K.write, walk = K.walk, size = K.size, is_dir = K.is_dir, exists = Exists,
		copy = K.copy, remove = K.remove, ini_set = K.ini_set, get = K.get, json = K.json,
		github_release = K.github_release, log = Log, step = function() end,
	}
	local function yes() return true end
	c.backup, c.added, c.track_new = yes, yes, yes
	function c.progress(_, text) if text then Phase((text:gsub("%.%.%.$", ""))) end end
	function c.fetch(url, path) must(Fetch_File(url, path)) return path end
	function c.unpack(archive, dest) return must(Unpack(archive, dest)) end
	c.unzip = c.unpack
	function c.run(exe, args, dir) return must(Run_Hidden(exe, args or "", dir or "")) end
	function c.ask(text, options) return Ask(text, options or { "OK" }) end
	function c.choose(text, items)
		local list = {}
		for i, it in ipairs(items) do
			list[i] = type(it) == "table" and (tostring(it.name or it[1] or i) .. "\t" .. (it.description or "")) or tostring(it)
		end
		return Ask(text, list)
	end
	function c.patch(file, patch, out) return must(Patch_File(file, patch, out or file)) end
	function c.patches(dir)
		dir = dir or o.files
		local out = {}
		for _, rel in ipairs(K.walk(dir)) do
			local e = K.ext_of(rel)
			if e == "ips" or e == "bps" or e == "ups" then out[#out + 1] = dir .. "/" .. rel end
		end
		table.sort(out)
		return out
	end
	function c.rom_crc(path) return Crc32_File(path) end
	-- the numbers crc_hex takes; whole ROMs go through rom_crc
	function c.crc_hex(n) return string.format("%08x", n) end
	function c.crc32(s)
		local crc = 0xFFFFFFFF
		for i = 1, #s do
			crc = crc ~ s:byte(i)
			for _ = 1, 8 do crc = (crc & 1 == 1) and (0xEDB88320 ~ (crc >> 1)) or (crc >> 1) end
		end
		return crc ~ 0xFFFFFFFF
	end
	return c
end

return K
