-- Ctrl+K palette: one read-only "search" command ranking passive nodes, gems (in the build and in the
-- database), equipped items, uniques, config options and sidebar stats.
-- Matching is plain case-insensitive text (string.find with plain=true): user input never becomes a Lua pattern.
local ctx = ...

local t_insert, t_sort = table.insert, table.sort

local MAX_LIMIT = 100
local MAX_QUERY = 100
-- Per-kind caps so one kind (usually nodes) can't push the others out of the list.
local KIND_CAP = { node = 15, gem = 8, gemdb = 6, item = 8, unique = 6, config = 8, stat = 8 }
-- Small per-kind offsets so equally good matches in the build beat database entries.
local KIND_BONUS = { node = 0, gem = 10, gemdb = -5, item = 5, unique = -5, config = 0, stat = 5 }
local NODE_TYPE_BONUS = { Keystone = 12, Notable = 8, Socket = 4 }
local NODE_TYPE_LABEL = { Keystone = "Keystone", Notable = "Notable", Socket = "Jewel socket", Normal = "Passive" }

local function plain(s) return StripEscapes(tostring(s or "")) end

-- Lowercased text, memoised: node/gem/unique text is static and recurs on every keystroke.
local lowerCache, lowerCount = {}, 0
local function lower(s)
	local l = lowerCache[s]
	if not l then
		if lowerCount > 50000 then lowerCache, lowerCount = {}, 0 end -- item text from the build can keep adding entries
		l = s:lower()
		lowerCache[s] = l
		lowerCount = lowerCount + 1
	end
	return l
end

-- 100 exact, 80 prefix, 60 word prefix, 40 substring, 20 all words present (multi-word queries); nil = no match.
local function matchScore(text, q, words)
	if type(text) ~= "string" or text == "" then return nil end
	local t = lower(text)
	local pos = t:find(q, 1, true)
	if pos then
		if pos == 1 then return #t == #q and 100 or 80 end
		while pos do
			if not t:sub(pos - 1, pos - 1):match("%w") then return 60 end
			pos = t:find(q, pos + 1, true)
		end
		return 40
	end
	if #words > 1 then
		for _, w in ipairs(words) do
			if not t:find(w, 1, true) then return nil end
		end
		return 20
	end
end

---------------------------------------------------------------- passive nodes
local function isStartNode(node)
	return node.type == "ClassStart" or node.type == "AscendClassStart"
end

-- Same as tree.lua: Abyssal Lich uses the Lich nodes.
local function effectiveAscendancy(spec)
	if spec.curAscendClassId == 0 then return nil end
	return spec.curAscendClass.replace or spec.curAscendClassBaseName
end

local function nodeResult(node, score, line)
	local spec = build.spec
	local reachable = node.pathDist and node.pathDist < 1000 -- 1000 = unreachable
	return {
		kind = "node", id = node.id, score = score,
		label = node.isAttribute and ("Attribute (" .. node.dn .. ")") or node.dn,
		detail = line or (node.sd and node.sd[1]) or "",
		type = NODE_TYPE_LABEL[node.type] or node.type,
		asc = node.ascendancyName,
		alloc = node.alloc and true or false,
		pathDist = (not node.alloc and reachable) and node.pathDist or nil,
		unreachable = (not node.alloc and not reachable) or nil,
		otherAsc = (node.ascendancyName and node.ascendancyName ~= effectiveAscendancy(spec)) or nil,
	}
end

local function searchNodes(q, words, out)
	local spec = build.spec
	local asc = effectiveAscendancy(spec)
	for _, node in pairs(spec.nodes) do
		-- Nodes without a group are not drawn (tree.lua treeData skips them), so the tree tab can't focus them.
		if node.group and node.dn and node.type ~= "OnlyImage" and not isStartNode(node) then
			local s, line = matchScore(node.dn, q, words), nil
			if not s and node.sd then
				for _, l in ipairs(node.sd) do
					local ls = matchScore(l, q, words)
					if ls then s, line = ls * 0.5, l break end -- stat text counts half as much as the name
				end
			end
			if s then
				s = s + (NODE_TYPE_BONUS[node.type] or 0)
				if node.alloc then
					s = s + 30
				else
					s = s - math.min(node.pathDist or 1000, 25) * 0.4
				end
				if node.ascendancyName and node.ascendancyName ~= asc then s = s - 15 end
				t_insert(out, nodeResult(node, s, line))
			end
		end
	end
end

---------------------------------------------------------------- gems
local function gemName(gem)
	if gem.nameSpec and gem.nameSpec ~= "" then return gem.nameSpec end
	local ge = gem.gemData and gem.gemData.grantedEffect or gem.grantedEffect
	return ge and ge.name or "<empty>"
end

local function groupLabel(g, gi)
	if g.label and g.label:match("%S") then return g.label end
	return plain(g.displayLabel or ("Group " .. gi))
end

local function gemResult(g, gi, gem, j, score)
	local ge = gem.gemData and gem.gemData.grantedEffect or gem.grantedEffect
	local detail = groupLabel(g, gi) .. " · level " .. tostring(gem.level) .. (gem.quality and gem.quality > 0 and ("/" .. gem.quality) or "")
	if gem.enabled == false or g.enabled == false then detail = detail .. " · disabled" end
	return { kind = "gem", group = gi, gem = j, score = score, label = gemName(gem), detail = detail,
		support = (ge and ge.support) == true, main = gi == build.mainSocketGroup or nil }
end

local function searchBuildGems(q, words, out)
	for gi, g in ipairs(build.skillsTab.socketGroupList) do
		for j, gem in ipairs(g.gemList) do
			local s = matchScore(gemName(gem), q, words)
			if s then t_insert(out, gemResult(g, gi, gem, j, s)) end
		end
	end
end

-- Gems a player can socket (same filter as skills.lua searchGems), cached per data table.
local gemDB = { data = nil, list = nil }
local function gemList()
	if gemDB.data ~= build.data then
		local list = {}
		for id, gem in pairs(build.data.gems) do
			local ge = gem.grantedEffect
			if not ge.fromItem and not ge.fromTree and not ge.legacy and not ge.hideFromSideBar then
				t_insert(list, { id = id, name = gem.name, support = ge.support == true, tags = gem.tagString })
			end
		end
		t_sort(list, function(a, b) return a.name < b.name end)
		gemDB.data, gemDB.list = build.data, list
	end
	return gemDB.list
end

local function searchGemDB(q, words, out)
	for _, gem in ipairs(gemList()) do
		local s = matchScore(gem.name, q, words)
		if s then
			t_insert(out, { kind = "gemdb", gemId = gem.id, name = gem.name, score = s, label = gem.name,
				detail = (gem.support and "Support" or "Skill") .. (gem.tags and gem.tags ~= "" and (" · " .. gem.tags) or ""),
				support = gem.support })
		end
	end
end

---------------------------------------------------------------- items
local MOD_LISTS = { "enchantModLines", "runeModLines", "implicitModLines", "explicitModLines" }

local function searchItems(q, words, out)
	local it = build.itemsTab
	for _, slot in ipairs(it.orderedSlots) do
		local item = it.items[slot.selItemId]
		if item then
			local name = item.title or item.name or "?"
			local s, line = matchScore(name, q, words), nil
			if not s then
				local bs = matchScore(item.baseName, q, words)
				if bs then s = bs * 0.8 end
			end
			if not s then
				for _, list in ipairs(MOD_LISTS) do
					for _, ml in ipairs(item[list] or {}) do
						local text = item:GetModLineVariantCount(ml) > 0 and itemLib.formatModLine(ml) -- nil for zero-value lines
						local ls = text and matchScore(plain(text), q, words)
						if ls then s, line = ls * 0.6, plain(text) break end
					end
					if s then break end
				end
			end
			if s then
				t_insert(out, { kind = "item", id = item.id, slot = slot.slotName, score = s, label = name,
					detail = slot.slotName .. " · " .. (line or item.baseName or ""), rarity = item.rarity })
			end
		end
	end
end

-- Sorted unique names (static once the DB has loaded).
local uniqueCache = nil
local function uniqueList()
	if not uniqueCache then
		while main.uniqueDB.loading do ctx.frame() end -- loaded by a coroutine on OnFrame (Main.lua:291)
		uniqueCache = {}
		for name, u in pairs(main.uniqueDB.list) do t_insert(uniqueCache, { name = name, u = u }) end
		t_sort(uniqueCache, function(a, b) return a.name < b.name end)
	end
	return uniqueCache
end

-- First visible non-socket slot the unique fits, so selecting it can open the items tab at that slot.
local function uniqueSlot(u)
	local it = build.itemsTab
	for _, slot in ipairs(it.orderedSlots) do
		if not slot.nodeId and not slot.parentSlot and slot:IsShown() and it:IsItemValidForSlot(u, slot.slotName) then
			return slot.slotName
		end
	end
end

local function searchUniques(q, words, out)
	for _, e in ipairs(uniqueList()) do
		local s = matchScore(e.u.title or e.name, q, words) or matchScore(e.name, q, words)
		if s then
			t_insert(out, { kind = "unique", name = e.name, score = s, label = e.u.title or e.name,
				detail = (e.u.baseName or "") .. (e.u.type and (" · " .. e.u.type) or ""), u = e.u })
		end
	end
end

---------------------------------------------------------------- config options and sidebar stats
local function configValueText(row)
	local v = row.value
	if v == nil then return nil end
	if row.type == "check" then return v and "yes" or "no" end
	if row.type == "list" then
		for _, item in ipairs(row.list or {}) do
			if item.val == v then return item.label end
		end
	end
	return tostring(v)
end

-- Rows the config tab lists by default: shown options plus non-default ones (config.lua configOptions).
local function configRows()
	local rows, seen = {}, {}
	for _, sec in ipairs(ctx.commands.configOptions.fn({}).sections) do
		for _, r in ipairs(sec.rows) do
			if r.var and not seen[r.var] then -- two rows can share a var (config.lua)
				seen[r.var] = true
				r.section = sec.name
				r.changed = r.value ~= nil and r.value ~= r.default
				t_insert(rows, r)
			end
		end
	end
	return rows
end

local function configResult(r, score)
	local label = r.label:gsub(":$", "")
	local value = r.changed and configValueText(r)
	return { kind = "config", var = r.var, score = score, label = label,
		detail = r.section .. (value and (" · " .. value) or ""), changed = r.changed or nil }
end

local function searchConfig(q, words, out)
	for _, r in ipairs(configRows()) do
		local s = matchScore(r.label, q, words)
		if not s then
			local vs = matchScore(r.var, q, words)
			if vs then s = vs * 0.7 end
		end
		if s then t_insert(out, configResult(r, s)) end
	end
end

local function statRows()
	for _, p in ipairs(ctx.stateProviders) do
		if p.name == "stats" then return p.fn() end
	end
	return {}
end

local function searchStats(q, words, out)
	for _, row in ipairs(statRows()) do
		if row.key and row.label then
			local label = plain(row.label)
			-- The raw output key ("Life") often names the stat better than the label ("Total Life").
			local s = matchScore(label, q, words)
			local ks = matchScore(row.key, q, words)
			if ks and (not s or ks * 0.9 > s) then s = ks * 0.9 end
			if s then
				t_insert(out, { kind = "stat", key = row.key, score = s, label = label, detail = plain(row.value),
					minion = row.actor == "minion" or nil })
			end
		end
	end
end

---------------------------------------------------------------- suggestions for an empty query
local function suggestions(limit)
	local out = {}
	local score = 1000
	local function add(r) r.score = score score = score - 1 t_insert(out, r) end
	local g = build.skillsTab.socketGroupList[build.mainSocketGroup]
	if g then
		for j, gem in ipairs(g.gemList) do add(gemResult(g, build.mainSocketGroup, gem, j, 0)) end
	end
	local nodes = {}
	for _, node in pairs(build.spec.allocNodes) do
		if node.type == "Keystone" or node.type == "Notable" then t_insert(nodes, node) end
	end
	t_sort(nodes, function(a, b)
		if a.type ~= b.type then return a.type == "Keystone" end
		return a.dn < b.dn
	end)
	for i = 1, math.min(#nodes, 12) do add(nodeResult(nodes[i], 0)) end
	for _, r in ipairs(configRows()) do
		if r.changed then add(configResult(r, 0)) end
	end
	while #out > limit do table.remove(out) end
	return out
end

---------------------------------------------------------------- command
ctx.register("search", function(args)
	local start = os.clock()
	local limit = math.max(1, math.min(tonumber(args.limit) or 40, MAX_LIMIT))
	local raw = type(args.q) == "string" and args.q or ""
	local q = raw:sub(1, MAX_QUERY):lower():gsub("^%s+", ""):gsub("%s+$", ""):gsub("%s+", " ")
	if q == "" then
		return { q = raw, results = suggestions(limit), ms = math.floor((os.clock() - start) * 1000) }
	end
	local words = {}
	for w in q:gmatch("%S+") do t_insert(words, w) end

	local byKind = { node = {}, gem = {}, gemdb = {}, item = {}, unique = {}, config = {}, stat = {} }
	searchNodes(q, words, byKind.node)
	searchBuildGems(q, words, byKind.gem)
	searchGemDB(q, words, byKind.gemdb)
	searchItems(q, words, byKind.item)
	searchUniques(q, words, byKind.unique)
	searchConfig(q, words, byKind.config)
	searchStats(q, words, byKind.stat)

	local results = {}
	for kind, list in pairs(byKind) do
		t_sort(list, function(a, b)
			-- Allocated nodes first, so ones matched only by stat text aren't capped away by unallocated names.
			if a.alloc ~= b.alloc then return a.alloc == true end
			if a.score ~= b.score then return a.score > b.score end
			return a.label < b.label
		end)
		-- Many small passives share name and text ("Shock Chance" x6): keep the best (nearest) unallocated one
		-- and count the rest in `more`.
		local seen, n = {}, 0
		for _, r in ipairs(list) do
			local key = kind == "node" and not r.alloc and (r.label .. "\0" .. r.detail)
			if key and seen[key] then
				seen[key].more = (seen[key].more or 0) + 1
			elseif n < KIND_CAP[kind] then
				if key then seen[key] = r end
				r.score = r.score + KIND_BONUS[kind]
				t_insert(results, r)
				n = n + 1
			end
		end
	end
	t_sort(results, function(a, b)
		if a.score ~= b.score then return a.score > b.score end
		if a.kind ~= b.kind then return a.kind < b.kind end
		return a.label < b.label
	end)
	while #results > limit do table.remove(results) end
	-- Slots only for the uniques actually returned (IsItemValidForSlot per slot is the slow part).
	for _, r in ipairs(results) do
		if r.kind == "unique" then
			r.slot = uniqueSlot(r.u)
			r.u = nil
		end
	end
	for _, r in ipairs(results) do r.score = math.floor(r.score * 10 + 0.5) / 10 end
	return { q = raw, results = results, ms = math.floor((os.clock() - start) * 1000) }
end)
