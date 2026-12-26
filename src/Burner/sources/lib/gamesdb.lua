-- GOG's public games database: art and facts for games of any store (no login needed).
local M = {}

local function text(x)
	if type(x) ~= "table" then return nil end
	return x["en-US"] or x["*"]
end

-- Summaries come with bits of HTML.
local function plain(s)
	if not s then return nil end
	s = s:gsub("<[^>]*>", " "):gsub("&nbsp;", " "):gsub("&quot;", '"'):gsub("&#39;", "'"):gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&amp;", "&")
	return (s:gsub("%s+", " "))
end

-- platform: "gog", "steam"...; id: the store's own id -> game fields for details(), or nil; and the
-- game's Steam app id when it's on Steam too
function M.details(platform, id)
	local body, status = Http_Get("https://gamesdb.gog.com/platforms/" .. platform .. "/external_releases/" .. id)
	if not body or status ~= 200 then return nil end
	local r = Json_Decode(body)
	if not r or type(r.game) ~= "table" then return nil end
	local g = r.game
	local function img(x)
		if type(x) ~= "table" or type(x.url_format) ~= "string" then return nil end
		return (x.url_format:gsub("{formatter}", ""):gsub("{ext}", "png"))
	end
	local out = {
		cover = img(g.vertical_cover),
		logo = img(g.logo),
		icon = img(g.square_icon) or img(g.icon),
		description = plain(text(g.summary)),
	}
	if type(g.first_release_date) == "string" then out.year = g.first_release_date:sub(1, 4) end
	if type(g.genres) == "table" then
		local tags = {}
		for _, genre in ipairs(g.genres) do
			local n = text(genre.name)
			if n then tags[#tags + 1] = n end
		end
		if #tags > 0 then out.tags = tags end
	end
	local steam_id
	for _, rel in ipairs(type(g.releases) == "table" and g.releases or {}) do
		if rel.platform_id == "steam" and tostring(rel.external_id):match("^%d+$") then
			steam_id = tostring(rel.external_id)
			break
		end
	end
	return out, steam_id
end

return M
