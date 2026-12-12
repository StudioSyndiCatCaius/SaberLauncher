-- Libretro Thumbnails: searches the libretro-thumbnails collection (box art + logos for most
-- retro systems, named after the No-Intro / Redump sets; github.com/libretro-thumbnails). Each
-- system's file list comes from GitHub's API once and is kept for 30 days.

local retro = require("retro")

local PLATFORMS = {
	"nes", "snes", "n64", "gb", "gbc", "gba", "nds", "3ds", "gc", "wii",
	"md", "sms", "gg", "pce", "a2600", "ps1", "ps2", "psp", "ps3", "psvita", "dc", "xbox",
}
local LABELS = {
	nes = "NES", snes = "SNES", n64 = "Nintendo 64", gb = "Game Boy", gbc = "Game Boy Color",
	gba = "Game Boy Advance", nds = "Nintendo DS", ["3ds"] = "Nintendo 3DS", gc = "GameCube", wii = "Wii",
	md = "Mega Drive / Genesis", sms = "Master System", gg = "Game Gear", pce = "PC Engine / TG-16",
	a2600 = "Atari 2600", ps1 = "PlayStation", ps2 = "PlayStation 2", psp = "PSP", ps3 = "PlayStation 3",
	psvita = "PS Vita", dc = "Dreamcast", xbox = "Xbox",
}

local options = { "All" }
for _, p in ipairs(PLATFORMS) do table.insert(options, LABELS[p]) end

local S = {
	name = "Libretro Thumbnails",
	description = "Search the libretro-thumbnails collection for retro box art and logos.",
	properties = {
		{ key = "platform", label = "Platform", type = "choice", options = options, default = "All",
			hint = "All searches every system (the first search downloads each list once)." },
		{ key = "limit", label = "Max results", type = "number", default = 60 },
		{ key = "one_region", label = "One result per game", type = "bool", default = true,
			hint = "Keep only the best region (USA / World / Europe...) of each title." },
	},
}

local MAX_AGE = 30 * 24 * 3600

-- labels (file names without .png) of a system's box art; cached
local function system_list(platform)
	local sys = retro.systems[platform]
	local cache = "boxarts_" .. platform .. ".txt"
	local text = Cache_Read(cache)
	if text then
		local stamp = tonumber(text:match("^(%d+)\n") or "0") or 0
		if os.time() - stamp < MAX_AGE then
			local out = {}
			for line in text:gmatch("\n([^\n]+)") do table.insert(out, line) end
			return out
		end
	end
	Status("Downloading the " .. LABELS[platform] .. " list…")
	local function stale()
		local out = {}
		for line in (text or ""):gmatch("\n([^\n]+)") do table.insert(out, line) end
		return out
	end
	local api = "https://api.github.com/repos/libretro-thumbnails/" .. retro.thumb_repo(platform) .. "/git/trees/"
	local hdr = { Accept = "application/vnd.github+json" }
	local function tree(ref)
		local body, status, err = Http_Get(api .. ref, hdr)
		local j = body and status == 200 and Json_Decode(body)
		if not j then
			Log(LABELS[platform] .. ": HTTP " .. tostring(status) .. " " .. tostring(err or (body and body:sub(1, 160)) or ""))
		end
		return j
	end
	local root = tree("master")
	local sha
	for _, e in ipairs((root and root.tree) or {}) do
		if e.path == "Named_Boxarts" then sha = e.sha end
	end
	local boxes = sha and tree(sha)
	if not boxes then return stale() end
	local out, parts = {}, { tostring(os.time()) }
	for _, e in ipairs(boxes.tree or {}) do
		-- regular files only (symlinks would download as their target's name)
		local label = e.mode == "100644" and e.path:match("^(.*)%.png$")
		if label then
			table.insert(out, label)
			table.insert(parts, label)
		end
	end
	Cache_Write(cache, table.concat(parts, "\n"))
	return out
end

local REGION_RANK = { USA = 1, World = 2, Europe = 3, Japan = 5 }
local function region_rank(label)
	if label:find("%[[hbt]") or label:find("[Hh]ack") or label:find("%(Proto") or label:find("%(Beta") then return 9 end
	local r = label:match("%(([^%)]+)%)") or ""
	local best = 9
	for part in r:gmatch("[^,]+") do
		best = math.min(best, REGION_RANK[part:gsub("^%s+", "")] or 8)
	end
	return best
end

function S.search(self, query)
	local words = {}
	for w in query:lower():gmatch("%S+") do table.insert(words, w) end
	if #words == 0 then return {} end
	local limit = tonumber(Prop("limit") or "60") or 60
	local one = Prop("one_region") ~= "0"
	local want = Prop("platform") or "All"
	local plats = {}
	for _, p in ipairs(PLATFORMS) do
		if want == "All" or want == LABELS[p] then table.insert(plats, p) end
	end

	local results = {}
	for _, p in ipairs(plats) do
		local best = {} -- clean title -> index in results
		for _, label in ipairs(system_list(p)) do
			local low = label:lower()
			local ok = true
			for _, w in ipairs(words) do
				if not low:find(w, 1, true) then ok = false break end
			end
			if ok then
				local title = retro.clean_title(label)
				local g = {
					id = p .. "/" .. label,
					title = title,
					platform = p,
					tags = label:match("%(([^%)]+)%)"),
					cover = retro.thumb_url(p, label, "Named_Boxarts"),
					logo = retro.thumb_url(p, label, "Named_Logos"),
					rank = region_rank(label),
				}
				local key = title:lower()
				local i = best[key]
				if not one or not i then
					table.insert(results, g)
					best[key] = #results
				elseif g.rank < results[i].rank then
					results[i] = g
				end
			end
		end
	end
	-- closest titles first: starts with the query, then shorter titles
	local q = query:lower()
	table.sort(results, function(a, b)
		-- official releases (a known region, no hack / homebrew tags) before the rest
		local ao, bo = a.rank < 8, b.rank < 8
		if ao ~= bo then return ao end
		local as, bs = a.title:lower():sub(1, #q) == q, b.title:lower():sub(1, #q) == q
		if as ~= bs then return as end
		if #a.title ~= #b.title then return #a.title < #b.title end
		return a.title < b.title
	end)
	local out = {}
	for i = 1, math.min(limit, #results) do
		results[i].rank = nil
		out[i] = results[i]
	end
	return out
end

return S
