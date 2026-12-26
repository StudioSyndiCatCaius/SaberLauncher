-- IGDB: search any game for its box art, year, genres and summary (no library of its own).
-- Needs a free Twitch developer app: https://dev.twitch.tv/console/apps (category "Application
-- Integration", OAuth redirect http://localhost). Paste its Client ID and a Client Secret.

local PLATFORMS = {
	["PC"] = "pc", ["Win"] = "pc", ["NES"] = "nes", ["SNES"] = "snes", ["N64"] = "n64",
	["GB"] = "gb", ["GBC"] = "gbc", ["GBA"] = "gba", ["NDS"] = "nds", ["3DS"] = "3ds",
	["NGC"] = "gc", ["Wii"] = "wii", ["Switch"] = "switch", ["Genesis/MegaDrive"] = "md",
	["SMS"] = "sms", ["Game Gear"] = "gg", ["TG16"] = "pce", ["Atari2600"] = "a2600",
	["PS1"] = "ps1", ["PS2"] = "ps2", ["PSP"] = "psp", ["PS3"] = "ps3", ["Vita"] = "psvita",
	["DC"] = "dc", ["XBOX"] = "xbox",
}

local function token()
	local tok = Prop("token")
	local exp = tonumber(Prop("token_expires") or "0") or 0
	if tok and tok ~= "" and os.time() < exp then return tok end
	local id, secret = Prop("client_id") or "", Prop("client_secret") or ""
	if id == "" or secret == "" then error("Set the Twitch Client ID and Client Secret first") end
	local body, status, err = Http_Post("https://id.twitch.tv/oauth2/token?client_id=" .. Url_Encode(id) ..
		"&client_secret=" .. Url_Encode(secret) .. "&grant_type=client_credentials", "")
	if not body then error("Twitch login failed: " .. tostring(err)) end
	local t = Json_Decode(body)
	if not t or not t.access_token then error("Twitch login failed (HTTP " .. tostring(status) .. "): " .. body:sub(1, 200)) end
	Prop_Set("token", t.access_token)
	Prop_Set("token_expires", tostring(os.time() + (t.expires_in or 3600) - 120))
	return t.access_token
end

local function query(endpoint, q)
	local body, status, err = Http_Post("https://api.igdb.com/v4/" .. endpoint, q, {
		["Client-ID"] = Prop("client_id"),
		["Authorization"] = "Bearer " .. token(),
		["Content-Type"] = "text/plain",
		["Accept"] = "application/json",
	})
	if not body then error("IGDB request failed: " .. tostring(err)) end
	if status ~= 200 then error("IGDB returned HTTP " .. tostring(status) .. ": " .. body:sub(1, 200)) end
	return Json_Decode(body) or {}
end

local function to_game(r)
	local g = { id = tostring(r.id), title = r.name, description = r.summary }
	if r.cover and r.cover.image_id then
		g.cover = "https://images.igdb.com/igdb/image/upload/t_cover_big_2x/" .. r.cover.image_id .. ".jpg"
	end
	if r.first_release_date then g.year = os.date("!%Y", r.first_release_date) end
	for _, p in ipairs(r.platforms or {}) do
		local id = p.abbreviation and PLATFORMS[p.abbreviation]
		if id then g.platform = id break end
	end
	local tags = {}
	for _, genre in ipairs(r.genres or {}) do tags[#tags + 1] = genre.name end
	if #tags > 0 then g.tags = tags end
	return g
end

return {
	name = "IGDB",
	description = "Search IGDB (Twitch) for box art and game info. Type in the Games tab's search box and press Enter.",

	properties = {
		{ key = "client_id", label = "Twitch Client ID" },
		{ key = "client_secret", label = "Twitch Client Secret", type = "secret", hint = "dev.twitch.tv/console/apps > your app > New Secret" },
		{ key = "limit", label = "Results per search", type = "number", default = "30" },
		{ key = "token", type = "hidden" },
		{ key = "token_expires", type = "hidden" },
	},

	actions = {
		{
			label = "Get Twitch app",
			run = function(self) Open_Url("https://dev.twitch.tv/console/apps") end,
		},
		{
			label = "Test connection",
			run = function(self)
				Prop_Set("token", "")
				token()
				Status("Connected")
				Log("Connected to IGDB.")
			end,
		},
	},

	search = function(self, text)
		local limit = tonumber(Prop("limit") or "30") or 30
		local q = ('search "%s"; fields name,summary,first_release_date,cover.image_id,platforms.abbreviation,genres.name; limit %d;')
			:format(text:gsub('"', ""), math.min(limit, 100))
		local out = {}
		for _, r in ipairs(query("games", q)) do out[#out + 1] = to_game(r) end
		return out
	end,
}
