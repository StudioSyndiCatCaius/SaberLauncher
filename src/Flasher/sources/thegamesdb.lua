-- TheGamesDB: search game info, box art and logos for PC and console games
-- (https://thegamesdb.net). Needs a free API key: https://forums.thegamesdb.net/viewforum.php?f=10

local API = "https://api.thegamesdb.net"

-- TheGamesDB platform id -> Flasher platform id
local PLATFORM = {
	[1] = "pc", [7] = "nes", [6] = "snes", [3] = "n64", [4] = "gb", [41] = "gbc", [5] = "gba",
	[8] = "nds", [4912] = "3ds", [2] = "gc", [9] = "wii", [4971] = "switch", [18] = "md", [35] = "sms",
	[20] = "gg", [34] = "pce", [22] = "a2600", [10] = "ps1", [11] = "ps2", [13] = "psp", [12] = "ps3",
	[39] = "psvita", [16] = "dc", [14] = "xbox",
}

local S = {
	name = "TheGamesDB",
	description = "Search TheGamesDB for game info, box art and logos (free API key).",
	properties = {
		{ key = "api_key", label = "API key", type = "secret",
			hint = "Request a public key on the TheGamesDB forums." },
		{ key = "limit", label = "Max results", type = "number", default = 40 },
	},
	actions = {
		{ label = "Get an API key", run = function(self)
			Open_Url("https://forums.thegamesdb.net/viewforum.php?f=10")
		end },
	},
}

local function key()
	local k = Prop("api_key")
	if not k or k == "" then error("TheGamesDB needs an API key (Sources tab).") end
	return k
end

local function get(path)
	local body, status, err = Http_Get(API .. path)
	if not body then error("TheGamesDB: " .. tostring(err)) end
	local j = Json_Decode(body)
	if status ~= 200 or not j then
		error("TheGamesDB: HTTP " .. tostring(status) .. " " .. ((j and j.status) or body:sub(1, 200)))
	end
	return j
end

local function base_url(b)
	if type(b) ~= "table" then return "https://cdn.thegamesdb.net/images/" end
	return b.original or b.large or b.medium or "https://cdn.thegamesdb.net/images/original/"
end

function S.search(self, query)
	local j = get("/v1.1/Games/ByGameName?apikey=" .. Url_Encode(key()) .. "&name=" .. Url_Encode(query)
		.. "&fields=overview,release_date,genres&include=boxart")
	local data = j.data or {}
	local boxart = (j.include and j.include.boxart) or {}
	local base = base_url(boxart.base_url)
	local arts = boxart.data or {}
	local out = {}
	local limit = tonumber(Prop("limit") or "40") or 40
	for _, g in ipairs(data.games or {}) do
		if #out >= limit then break end
		local cover
		for _, a in ipairs(arts[tostring(g.id)] or {}) do
			if a.type == "boxart" and a.side == "front" then cover = base .. a.filename break end
		end
		table.insert(out, {
			id = tostring(g.id),
			title = g.game_title,
			platform = PLATFORM[tonumber(g.platform) or -1] or "",
			year = g.release_date and g.release_date:match("^(%d%d%d%d)") or nil,
			description = g.overview,
			cover = cover,
		})
	end
	return out
end

-- logo (clear logo) on demand
function S.details(self, game)
	local j = get("/v1/Games/Images?apikey=" .. Url_Encode(key()) .. "&games_id=" .. Url_Encode(game.id)
		.. "&filter%5Btype%5D=clearlogo,boxart")
	local d = j.data or {}
	local base = base_url(d.base_url)
	local out = {}
	for _, a in ipairs((d.images or {})[game.id] or {}) do
		if a.type == "clearlogo" and not out.logo then out.logo = base .. a.filename end
		if a.type == "boxart" and a.side == "front" and not out.cover then out.cover = base .. a.filename end
	end
	return out
end

return S
