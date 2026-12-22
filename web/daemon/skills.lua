-- Skills subsystem: socket groups and gems.
-- Groups and gems are addressed by 1-based index (or label / gem name) and re-read from
-- build.skillsTab.socketGroupList on every call: undo and skill-set switches replace that table
-- (SkillsTab.lua:1786-1787) and CalcSetup adds/removes generated groups during recalc.
local ctx = ...

-- Quality corruption (Vaal Orb: quality +/-1 to 3) isn't in PoB's gem format, which stores only corrupted +
-- corruptLevel. PoBrowser2 keeps it on the gem as qualityBase (what the user typed) and qualityCorrupt (-3..3);
-- gem.quality stays max(0, base + corruption) so PoB's calcs and PoB desktop see the real quality. The two values are
-- written as extra <Gem> attributes by wrapping SkillsTab:Save/LoadSkill (PoB ignores unknown attributes on load).
do
	local cls = common.classes.SkillsTab
	if cls and not cls.pobrowserQualityHooks then
		cls.pobrowserQualityHooks = true
		local origSave, origLoadSkill = cls.Save, cls.LoadSkill
		function cls:Save(xml)
			origSave(self, xml)
			-- Same order as SkillsTab:Save: skill sets, then each set's groups followed by its removed groups (sorted keys).
			local nodes = {}
			for _, setNode in ipairs(xml) do
				if setNode.elem == "SkillSet" then
					for _, skillNode in ipairs(setNode) do if skillNode.elem == "Skill" then nodes[#nodes + 1] = skillNode end end
				end
			end
			local k = 0
			for _, setId in ipairs(self.skillSetOrderList) do
				local set = self.skillSets[setId]
				local groups = {}
				for _, g in ipairs(set.socketGroupList) do groups[#groups + 1] = g end
				local keys = {}
				for key in pairs(set.removedSocketGroupList or {}) do keys[#keys + 1] = key end
				table.sort(keys)
				for _, key in ipairs(keys) do groups[#groups + 1] = set.removedSocketGroupList[key] end
				for _, g in ipairs(groups) do
					k = k + 1
					local node = nodes[k]
					if node then
						local j = 0
						for _, gemNode in ipairs(node) do
							if gemNode.elem == "Gem" then
								j = j + 1
								local gem = g.gemList[j]
								if gem and gem.qualityCorrupt and gem.qualityCorrupt ~= 0 then
									gemNode.attrib.qualityBase = tostring(gem.qualityBase or gem.quality)
									gemNode.attrib.qualityCorrupt = tostring(gem.qualityCorrupt)
								end
							end
						end
					end
				end
			end
		end
		function cls:LoadSkill(node, skillSetId)
			local set = self.skillSets[skillSetId]
			local before = set and #set.socketGroupList or 0
			origLoadSkill(self, node, skillSetId)
			set = self.skillSets[skillSetId]
			local g = set and #set.socketGroupList > before and set.socketGroupList[#set.socketGroupList]
			if not g then return end -- removed groups and skipped nodes keep plain quality
			-- SkillsTab:LoadSkill adds one gem per child node, in order (SkillsTab.lua:326-401), like Save writes them.
			local j = 0
			for _, gemNode in ipairs(node) do
				if gemNode.elem == "Gem" then
					j = j + 1
					local corrupt = tonumber(gemNode.attrib.qualityCorrupt)
					local gem = g.gemList[j]
					if gem and corrupt and corrupt >= -3 and corrupt <= 3 and corrupt ~= 0 then
						gem.qualityBase = tonumber(gemNode.attrib.qualityBase) or gem.quality
						gem.qualityCorrupt = corrupt
						gem.quality = math.max(0, gem.qualityBase + corrupt)
					end
				end
			end
		end
	end
end

local DIGIT_HEX = { ["0"] = "#000000", ["1"] = "#ff4040", ["2"] = "#40ff40", ["3"] = "#6060ff", ["4"] = "#ffff40",
	["5"] = "#ff40ff", ["6"] = "#40ffff", ["7"] = "#ffffff", ["8"] = "#b3b3b3", ["9"] = "#666666" } -- same as app.js colorText

local WEAPON_SETS = { both = "Both", ["set 1"] = "Set 1", ["set 2"] = "Set 2", ["1"] = "Set 1", ["2"] = "Set 2" }

-- PasteSocketGroup's gem line pattern (SkillsTab.lua:701).
local GEM_LINE = "^([ %a':]+) (%d+)/(%d+)%s*(%u*)%s+([%d%.]+)%s*(C?)([+%-]?%d*)%s*$"
local PASTE_FORMAT = "Expected optional header lines 'Label: <text>' and 'Weapon Set: Both|Set 1|Set 2', then one gem per line:\n"
	.. "  [skillId:<SkillId> ]<Gem Name> <level>/<quality> [DISABLED] <count> [C|C+1|C-1]\n"
	.. "e.g. 'Fireball 20/0  1' or 'Fire Mastery 1/0 DISABLED 1'. The count is required; names may only contain letters, spaces, ' and :."

local function colorHex(code)
	if type(code) ~= "string" then return DIGIT_HEX["8"] end
	local hex = code:match("^%^x(%x%x%x%x%x%x)")
	if hex then return "#" .. hex:upper() end
	return DIGIT_HEX[code:match("^%^(%d)") or "8"]
end

local function grantedEffectOf(gem)
	return gem.gemData and gem.gemData.grantedEffect or gem.grantedEffect
end

local function gemName(gem)
	local ge = grantedEffectOf(gem)
	if gem.nameSpec and gem.nameSpec ~= "" then return gem.nameSpec end
	return ge and ge.name or "<empty>"
end

local function isLockedGem(g, j)
	return (j == 1 and (g.source or g.sourceItem or g.sourceNode)) and true or false
end

-- Same rule as PoB's displayLabel (CalcSetup.lua:2413-2431), computed here because displayLabel is only
-- written by a MAIN recalc and is missing or stale right after a change.
local function groupName(g)
	if g.label and g.label:match("%S") then return g.label end
	local names = {}
	for _, gem in ipairs(g.gemList) do
		local ge = grantedEffectOf(gem)
		if ge and not ge.support and gem.enabled then names[#names + 1] = gemName(gem) end
	end
	return #names > 0 and table.concat(names, ", ") or "<No active skills>"
end

local function listGroups()
	local parts = {}
	for i, g in ipairs(build.skillsTab.socketGroupList) do parts[#parts + 1] = i .. ": " .. groupName(g) end
	return #parts > 0 and table.concat(parts, "; ") or "(none)"
end

local function findGroup(ref)
	local list = build.skillsTab.socketGroupList
	if ref == nil then error("missing 'group' (index or label). Groups: " .. listGroups(), 0) end
	local n = tonumber(ref)
	if n then
		if list[n] then return list[n], n end
		error("no skill group " .. tostring(ref) .. ". Groups: " .. listGroups(), 0)
	end
	if type(ref) ~= "string" then error("'group' must be an index or a label", 0) end
	local lower, hits = ref:lower(), {}
	for i, g in ipairs(list) do
		if (g.label or ""):lower() == lower or groupName(g):lower() == lower then hits[#hits + 1] = i end
	end
	if #hits == 1 then return list[hits[1]], hits[1] end
	if #hits > 1 then error("several groups match '" .. ref .. "' (" .. table.concat(hits, ", ") .. "); use the index. Groups: " .. listGroups(), 0) end
	error("no skill group named '" .. ref .. "'. Groups: " .. listGroups(), 0)
end

local function findGem(g, ref)
	if ref == nil then error("missing 'gem' (index or name)", 0) end
	local function choices()
		local parts = {}
		for j, gem in ipairs(g.gemList) do parts[#parts + 1] = j .. ": " .. gemName(gem) end
		return #parts > 0 and table.concat(parts, "; ") or "(none)"
	end
	local n = tonumber(ref)
	if n then
		if g.gemList[n] then return g.gemList[n], n end
		error("no gem " .. tostring(ref) .. " in " .. groupName(g) .. ". Gems: " .. choices(), 0)
	end
	if type(ref) ~= "string" then error("'gem' must be an index or a name", 0) end
	local lower, hits = ref:lower(), {}
	for j, gem in ipairs(g.gemList) do
		if gemName(gem):lower() == lower then hits[#hits + 1] = j end
	end
	if #hits == 1 then return g.gemList[hits[1]], hits[1] end
	if #hits > 1 then error("several gems in " .. groupName(g) .. " are named '" .. ref .. "'; use the index. Gems: " .. choices(), 0) end
	error("no gem '" .. ref .. "' in " .. groupName(g) .. ". Gems: " .. choices(), 0)
end

-- Optional identity check for index-addressed edits: the browser sends the label/name it showed, so a
-- click made before the previous change's refresh landed can't hit whatever now sits at that index.
local function checkExpected(g, gem, args)
	if (args.expectLabel ~= nil and groupName(g) ~= args.expectLabel)
		or (gem and args.expectName ~= nil and gemName(gem) ~= args.expectName) then
		error("the skill list changed; try again", 0)
	end
end

-- Post-recalc index of a group/gem table: CalcSetup can remove or merge groups during recalc (CalcSetup.lua:2086-2100).
local function indexOf(list, x)
	for i, v in ipairs(list) do if v == x then return i end end
end

local function usableGem(gem)
	local ge = gem.grantedEffect
	return not ge.fromItem and not ge.fromTree and not ge.legacy and not ge.hideFromSideBar
end

-- Filters for mouse-only gem search. Tags: the gem's visible tag list (tagString, e.g. "Attack, Melee, Strike, AoE").
-- Keywords: the capitalised game terms in its description (PoB's descriptions carry no keyword markup; the game
-- capitalises its terms: "Block", "Bleeding", "Fully Breaking", "Armour"), found mid-sentence.
local function tagList(gem)
	local out = {}
	for tag in ((gem.tagString or "") .. ","):gmatch("%s*([^,]-)%s*,") do if tag ~= "" then out[#out + 1] = tag end end
	return out
end
local KEYWORD_STOP = {}
for w in ("The This These That Those When While Each Every You Your Does Do Can Cannot After Also Only However "
	.. "Alternatively For Non Using Holding Targeting Targets Highlights Supported Supports Modifier Unique Limit Damage "
	.. "Skill Skills Spell Spells Attack Attacks If Then It Its Is Are All Any Has Have Gain Gains Deal Deals Hit Hits "
	.. "Hitting Enemies Enemy Allies Ally Target Releasing Reusing Dealing Consume Consumes Consuming Can't Instead"):gmatch("%S+") do
	KEYWORD_STOP[w] = true
end
local VOWEL = { a = true, e = true, i = true, o = true, u = true }
-- Base form of a phrase's last word: Stunned/Stunning/Stuns -> Stun, Ignited/Igniting -> Ignite, Strikes -> Strike.
local function baseForm(phrase, known)
	local head, last = phrase:match("^(.- ?)(%a+)$")
	if not last then return phrase end
	local cands = {}
	local stem = last:match("^(.-)ing$") or last:match("^(.-)ed$")
	if stem and #stem >= 3 then
		cands[#cands + 1] = stem
		if stem:sub(-1) == stem:sub(-2, -2) then cands[#cands + 1] = stem:sub(1, -2) end -- Stunn -> Stun
		cands[#cands + 1] = stem .. "e" -- Ignit -> Ignite
	end
	local single = last:match("^(.-)s$")
	if single and #single >= 3 and not last:match("ss$") then cands[#cands + 1] = single end
	for _, c in ipairs(cands) do if known[head .. c] then return head .. c end end
	return phrase
end
-- Keyword phrases of one description: runs of capitalised words (at most 3) after each sentence's first word,
-- without filler words or a trailing "Skill(s)".
local function descKeywords(text)
	local found = {}
	for sentence in ((text or "") .. "."):gmatch("([^%.!%?]+)[%.!%?]") do
		local words, run = {}, {}
		for w in sentence:gmatch("[%a'%-]+") do words[#words + 1] = w end
		local function flush()
			while #run > 0 and (KEYWORD_STOP[run[#run]]) do run[#run] = nil end
			while #run > 0 and KEYWORD_STOP[run[1]] do table.remove(run, 1) end
			if #run > 0 and #run <= 3 then found[table.concat(run, " ")] = true end
			run = {}
		end
		for i = 2, #words do
			local w = words[i]:gsub("'s$", "")
			if w:match("^%u") and not KEYWORD_STOP[w] then run[#run + 1] = w else flush() end
		end
		flush()
	end
	return found
end
local keywordBase -- phrase -> base form, built with the filter options
local function gemKeywords(gem)
	if not gem.pobrowserKeywords then
		local set = {}
		for phrase in pairs(descKeywords(gem.grantedEffect.description)) do set[keywordBase and keywordBase[phrase] or phrase] = true end
		gem.pobrowserKeywords = set
	end
	return gem.pobrowserKeywords
end
local function gemMatchesFilters(gem, f)
	local ge = gem.grantedEffect
	if f.weapon and not (ge.weaponTypes and ge.weaponTypes[f.weapon]) then return false end
	if f.maxTier and not ((gem.Tier or 0) > 0 and gem.Tier <= f.maxTier) then return false end
	if f.color and ge.color ~= f.color then return false end
	if f.tag then
		local ok = false
		for _, tag in ipairs(tagList(gem)) do if tag == f.tag then ok = true end end
		if not ok then return false end
	end
	if f.keyword and not gemKeywords(gem)[f.keyword] then return false end
	return true
end
-- Ranked gem search: 0 exact, 1 prefix, 2 word prefix, 3 contains, 4 tag. With filters and no text, every match (by name).
local function searchGems(q, support, limit, filters)
	local lower = (q or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
	local hits = {}
	for id, gem in pairs(build.data.gems) do
		local ge = gem.grantedEffect
		if usableGem(gem) and (support == nil or (ge.support == true) == support) and (not filters or gemMatchesFilters(gem, filters)) then
			local name = gem.name:lower()
			local rank
			if lower == "" or name == lower then rank = 0
			elseif name:sub(1, #lower) == lower then rank = 1
			elseif (" " .. name):find(" " .. lower, 1, true) then rank = 2
			elseif name:find(lower, 1, true) then rank = 3
			elseif gem.tags[lower] or (", " .. (gem.tagString or ""):lower() .. ","):find(", " .. lower .. ",", 1, true) then rank = 4
			end
			if rank then hits[#hits + 1] = { rank = rank, id = id, gem = gem } end
		end
	end
	table.sort(hits, function(a, b)
		if a.rank ~= b.rank then return a.rank < b.rank end
		if a.gem.name ~= b.gem.name then return a.gem.name < b.gem.name end
		return a.id < b.id
	end)
	local out = {}
	for i = 1, math.min(#hits, limit) do
		local gem, id = hits[i].gem, hits[i].id
		local ge = gem.grantedEffect
		local lvl = ge.levels[gem.naturalMaxLevel] or {}
		out[i] = {
			id = id, name = gem.name, support = ge.support == true, lineage = ge.isLineage == true,
			meta = gem.tags.meta == true, persistent = gem.tags.persistent == true,
			gemType = gem.gemType, tagString = gem.tagString,
			reqStr = gem.reqStr, reqDex = gem.reqDex, reqInt = gem.reqInt,
			naturalMaxLevel = gem.naturalMaxLevel, spirit = lvl.spiritReservationFlat,
			-- Game-data support tier (shown in PoB's gem tooltip, GemTooltip.lua:66); 0 = never drops.
			tier = ge.support and not ge.isLineage and gem.Tier or nil,
			-- Attribute colour, as PoB colours gems (SkillsTab.lua:1389): 1 Str/red, 2 Dex/green, 3 Int/blue.
			color = colorHex(({ colorCodes.STRENGTH, colorCodes.DEXTERITY, colorCodes.INTELLIGENCE })[ge.color] or colorCodes.NORMAL),
		}
	end
	return out
end

-- Resolve a gem name or id to a data.gems key.
local function resolveGemId(ref)
	if type(ref) ~= "string" or not ref:match("%S") then error("gem name or id required", 0) end
	local data = build.data
	if data.gems[ref] then return ref end
	if data.skills[ref] and data.gemForSkill[data.skills[ref]] then return data.gemForSkill[data.skills[ref]] end -- grantedEffect id, e.g. FireballPlayer
	-- Prefer gems a player can socket; fall back to item/tree-granted ones (e.g. Lightning Bolt, Mace Strike),
	-- several of which share a name (gemForBaseName would pick one of them arbitrarily).
	local lower, hits, granted = ref:lower(), {}, {}
	for id, gem in pairs(data.gems) do
		if gem.name:lower() == lower then
			local ge = gem.grantedEffect
			table.insert((ge.fromItem or ge.fromTree) and granted or hits, id)
		end
	end
	if #hits == 0 then hits = granted end
	if #hits == 1 then return hits[1] end
	if #hits > 1 then
		table.sort(hits)
		local parts = {}
		for _, id in ipairs(hits) do parts[#parts + 1] = data.gems[id].name .. " (" .. id .. ", skill " .. tostring(data.gems[id].grantedEffectId) .. ")" end
		error("ambiguous gem name '" .. ref .. "': " .. table.concat(parts, "; ") .. ". Pass the id instead.", 0)
	end
	local id = data.gemForBaseName[lower] -- also accepts "<Name> Support"
	if id then return id end
	local suggestions = {}
	for _, s in ipairs(searchGems(ref, nil, 5)) do suggestions[#suggestions + 1] = s.name end
	error("unknown gem '" .. ref .. "'" .. (#suggestions > 0 and (". Did you mean: " .. table.concat(suggestions, ", ") .. "?") or ""), 0)
end

local function checkInt(v, name, min, max)
	if v == nil then return nil end
	local n = tonumber(v)
	if not n or n ~= math.floor(n) or n < min or (max and n > max) then
		error("'" .. name .. "' must be an integer " .. (max and ("from " .. min .. " to " .. max) or (">= " .. min)), 0)
	end
	return n
end

local function checkBool(v, name)
	if v == nil then return nil end
	if type(v) ~= "boolean" then error("'" .. name .. "' must be true or false", 0) end
	return v
end

-- Every mutation ends here (map_2 commit helper). UpdateGlobalGemCountAssignments feeds the lineage and
-- gem-group-count warnings; headless it otherwise only runs from SetDisplayGroup/UpdateGemSlots (SkillsTab.lua:1204-1230).
local function commit(g)
	local t = build.skillsTab
	if g then
		t:ProcessSocketGroup(g)
		g.displayLabel = groupName(g) -- lineage warning "Locations" read it (SkillsTab.lua:1829,1839)
	end
	t:UpdateGlobalGemCountAssignments()
	t:AddUndoState()
	build.buildFlag = true
end

-- Append a gem the way the gem-name callback does (SkillsTab.lua:815-875). Returns its index.
local function insertGem(g, gemId, level, quality)
	local t = build.skillsTab
	local inst = { nameSpec = "", level = 1, quality = quality or math.min(t.defaultGemQuality or 0, 20), enabled = true,
		enableGlobal1 = true, enableGlobal2 = true, count = 1, new = true, corrupted = false, corruptLevel = 0, gemId = gemId }
	table.insert(g.gemList, inst)
	t:ProcessSocketGroup(g)
	if not inst.gemData then error(inst.errMsg or ("cannot add gem " .. gemId), 0) end -- e.g. hideFromSideBar gems
	-- ProcessSocketGroup only clears `new` when it didn't take the level-change branch (SkillsTab.lua:1362-1369);
	-- a surviving `new` would reset our level on the commit pass.
	inst.new = nil
	inst.level = level or t:ProcessGemLevel(inst.gemData)
	inst.naturalMaxLevel = inst.gemData.naturalMaxLevel
	if not level and t.defaultCorruptionLevel == 1 then -- "corrupted maximum" default gem level option
		inst.corrupted, inst.corruptLevel = true, 1
	end
	return #g.gemList
end

-- Accepts "Fireball", "<id>", or { name|id, level?, quality? }.
local function parseGemSpec(spec)
	if type(spec) == "table" then
		return resolveGemId(spec.id or spec.name), checkInt(spec.level, "level", 1, 40), checkInt(spec.quality, "quality", 0, 20)
	end
	return resolveGemId(spec)
end

local function pasteGroup(text)
	local t = build.skillsTab
	text = sanitiseText(text)
	local lines, gemLines = {}, 0
	for line in text:gmatch("[^\r\n]+") do
		if line:match("^%s*Slot:") then
			-- Dropped: a slot on a non-generated group makes it a legacy support group that CalcSetup
			-- may merge into a generated group and delete (CalcSetup.lua:1873-1918).
		elseif line:match("^%s*Label: ") or line:match("^%s*Weapon Set: ") then
			lines[#lines + 1] = line
		elseif line:match("%S") then
			local body = line:gsub("^skillId:%w+ ", "")
			local name = body:match(GEM_LINE)
			if not name then error("could not parse line '" .. line .. "'.\n" .. PASTE_FORMAT, 0) end
			local skillId = line:match("^skillId:(%w+) ")
			if skillId and not (build.data.skills[skillId] and build.data.skills[skillId].baseTypeName == name) then
				error("skillId '" .. skillId .. "' does not belong to '" .. name .. "' (PoB would silently ignore it)", 0)
			end
			lines[#lines + 1] = line
			gemLines = gemLines + 1
		end
	end
	if gemLines == 0 then error("no gem lines found.\n" .. PASTE_FORMAT, 0) end
	local before = #t.socketGroupList
	t:PasteSocketGroup(table.concat(lines, "\n")) -- Paste() is a nil stub headless, so the argument is used (SkillsTab.lua:675)
	if #t.socketGroupList ~= before + 1 then error("PoB did not add a group.\n" .. PASTE_FORMAT, 0) end
	local g = t.socketGroupList[#t.socketGroupList]
	for _, gem in ipairs(g.gemList) do
		if gem.errMsg then error(gem.errMsg .. " (use the 'skillId:<SkillId> ' prefix or a more exact name)", 0) end
	end
	return g
end

ctx.register("addGroup", function(args)
	local t = build.skillsTab
	local g, gi
	if args.text ~= nil then
		if type(args.text) ~= "string" then error("'text' must be a string", 0) end
		g = pasteGroup(args.text)
		if args.label ~= nil then g.label = tostring(args.label) end
	else
		if type(args.gems) ~= "table" or #args.gems == 0 then
			error("addGroup needs 'gems' (list of names/ids or {name|id, level?, quality?}) or 'text' (PoB skill group copy format)", 0)
		end
		local specs = {}
		for i, spec in ipairs(args.gems) do specs[i] = { parseGemSpec(spec) } end -- resolve everything before mutating
		g = { label = args.label and tostring(args.label) or "", enabled = true, gemList = {} }
		table.insert(t.socketGroupList, g)
		for _, s in ipairs(specs) do insertGem(g, s[1], s[2], s[3]) end
	end
	commit(g)
	ctx.recalc() -- runMutation recalcs again; harmless
	gi = indexOf(t.socketGroupList, g)
	local names = {}
	for _, gem in ipairs(g.gemList) do names[#names + 1] = gemName(gem) end
	return { group = gi, gems = names }, "Added skill group " .. groupName(g) .. " (" .. table.concat(names, ", ") .. ")"
end, { mutates = true })

-- Headless replica of SkillListControl:OnSelDelete without the confirm popup (SkillListControl.lua:139-173).
ctx.register("removeGroup", function(args)
	local t = build.skillsTab
	local g, gi = findGroup(args.group)
	checkExpected(g, nil, args)
	if g.source then error(groupName(g) .. " is granted by " .. tostring(g.source) .. " and cannot be removed", 0) end
	local name = groupName(g)
	table.remove(t.socketGroupList, gi)
	if t.displayGroup == g then t:SetDisplayGroup() end
	if build.mainSocketGroup > gi then build.mainSocketGroup = build.mainSocketGroup - 1 end
	local sn = build.calcsTab.input.skill_number
	if sn and sn > gi then build.calcsTab.input.skill_number = sn - 1 end
	commit(nil)
	return { removed = name }, "Removed skill group " .. name
end, { mutates = true })

ctx.register("setGroup", function(args)
	local t = build.skillsTab
	local g, gi = findGroup(args.group)
	checkExpected(g, nil, args)
	local name = groupName(g)
	local changes = {}
	local label = args.label
	if label ~= nil then
		label = tostring(label):gsub("%c", "")
		if label ~= (g.label or "") then
			changes[#changes + 1] = label:match("%S") and ("label → " .. label) or "label cleared"
			g.label = label
		end
	end
	local enabled = checkBool(args.enabled, "enabled")
	if enabled ~= nil and enabled ~= (g.enabled ~= false) then
		g.enabled = enabled
		changes[#changes + 1] = enabled and "enabled" or "disabled"
	end
	local full = checkBool(args.includeInFullDPS, "includeInFullDPS")
	if full ~= nil and full ~= (g.includeInFullDPS == true) then
		g.includeInFullDPS = full
		changes[#changes + 1] = full and "included in Full DPS" or "excluded from Full DPS"
	end
	if args.weaponSet ~= nil then
		local want = WEAPON_SETS[tostring(args.weaponSet):lower()]
		if not want then error("'weaponSet' must be one of: Both, Set 1, Set 2", 0) end
		local cur = t:GetSocketGroupWeaponSetLabel(g)
		if want ~= cur then
			if t:IsSocketGroupWeaponSetLocked(g) then error(name .. " can only be used in the weapon set that grants it (" .. cur .. ")", 0) end
			if g.forcedBoth then error(name .. " reserves Spirit in all weapon sets and must stay on Both", 0) end
			g.set1 = want ~= "Set 2"
			g.set2 = want ~= "Set 1"
			changes[#changes + 1] = "weapon set " .. cur .. " → " .. want
		end
	end
	if #changes == 0 then return nil, false end
	commit(g)
	return { group = gi }, name .. ": " .. table.concat(changes, ", ")
end, { mutates = true })

ctx.register("addGem", function(args)
	local g = findGroup(args.group)
	checkExpected(g, nil, args)
	local id = resolveGemId(args.id or args.name or args.gem)
	local gem = g.gemList[insertGem(g, id, checkInt(args.level, "level", 1, 40), checkInt(args.quality, "quality", 0, 20))]
	commit(g)
	ctx.recalc() -- runMutation recalcs again; harmless
	return { group = indexOf(build.skillsTab.socketGroupList, g), gem = indexOf(g.gemList, gem), name = gemName(gem), level = gem.level, quality = gem.quality },
		"Added " .. gemName(gem) .. " to " .. groupName(g)
end, { mutates = true })

ctx.register("removeGem", function(args)
	local g, gi = findGroup(args.group)
	local gem, j = findGem(g, args.gem)
	checkExpected(g, gem, args)
	if isLockedGem(g, j) then error(gemName(gem) .. " is granted by " .. tostring(g.source or "an item or passive") .. " and cannot be removed", 0) end
	local name, groupLabel = gemName(gem), groupName(g)
	table.remove(g.gemList, j)
	commit(g)
	return { group = gi, removed = name }, "Removed " .. name .. " from " .. groupLabel
end, { mutates = true })

local CORRUPT_LABEL = { [-1] = "-1 to Gem Level", [0] = "Corrupted", [1] = "+1 to Gem Level" }
local function corruptText(gem)
	if not gem.corrupted then return "Not Corrupted" end
	if (gem.qualityCorrupt or 0) ~= 0 then return string.format("%+d%% Quality", gem.qualityCorrupt) end
	return CORRUPT_LABEL[gem.corruptLevel or 0] or tostring(gem.corruptLevel)
end

ctx.register("setGem", function(args)
	local g, gi = findGroup(args.group)
	local gem, j = findGem(g, args.gem)
	checkExpected(g, gem, args)
	if isLockedGem(g, j) then error(gemName(gem) .. " is granted by " .. tostring(g.source or "an item or passive") .. " and cannot be edited", 0) end
	local level = checkInt(args.level, "level", 1, 40)
	local quality = checkInt(args.quality, "quality", 0, 20) -- typed quality (Gemcutter's Prism: up to 20)
	local enabled = checkBool(args.enabled, "enabled")
	local corrupted = checkBool(args.corrupted, "corrupted")
	local corruptLevel = checkInt(args.corruptLevel, "corruptLevel", -1, 1)
	local qualityCorrupt = checkInt(args.qualityCorrupt, "qualityCorrupt", -3, 3)
	local count = checkInt(args.count, "count", 1, 100)
	local before = { level = gem.level, quality = gem.quality, base = gem.qualityBase or gem.quality, enabled = gem.enabled, count = gem.count or 1, corrupt = corruptText(gem) }
	if level then gem.level = level end
	-- quality = what the user typed (base); a quality corruption is applied on top of it.
	local base = quality or gem.qualityBase or gem.quality
	local qc = gem.qualityCorrupt or 0
	if qualityCorrupt ~= nil then qc = qualityCorrupt end
	if corrupted == false or (corruptLevel and corruptLevel ~= 0) then qc = 0 end -- one Vaal outcome per gem
	if qc ~= 0 then corrupted, corruptLevel = true, 0 end
	gem.qualityCorrupt = qc ~= 0 and qc or nil
	gem.qualityBase = qc ~= 0 and base or nil
	gem.quality = math.max(0, base + qc)
	if count then gem.count = count end
	if enabled ~= nil and enabled ~= gem.enabled then
		gem.enabled = enabled
		-- The UI callback (SkillsTab.lua:1037) does this unguarded and errors on gemData = nil.
		if not (gem.gemData and gem.gemData.vaalGem) then gem.enableGlobal1, gem.enableGlobal2 = true, true end
	end
	if corruptLevel then
		gem.corruptLevel = corruptLevel
		if corruptLevel ~= 0 then gem.corrupted = true end
	end
	if corrupted ~= nil then
		gem.corrupted = corrupted
		if not corrupted then gem.corruptLevel = 0 end
	end
	build.skillsTab:ProcessSocketGroup(g) -- clamps the level (calcLib.validateGemLevel) before we compare
	if level and gem.level ~= level then
		local ge = grantedEffectOf(gem)
		error(gemName(gem) .. " has no level " .. level .. " (max " .. (ge and #ge.levels or "?") .. ")", 0)
	end
	local name, changes = gemName(gem), {}
	if gem.level ~= before.level then changes[#changes + 1] = "level " .. before.level .. " → " .. gem.level end
	if gem.quality ~= before.quality then changes[#changes + 1] = "quality " .. before.quality .. " → " .. gem.quality end
	-- A typed change can leave the effective quality unchanged (e.g. 1 -> 3 with -3 corruption, both 0): still a change.
	local afterBase = gem.qualityBase or gem.quality
	if afterBase ~= before.base and gem.quality == before.quality then changes[#changes + 1] = "typed quality " .. before.base .. " → " .. afterBase end
	if (gem.count or 1) ~= before.count then changes[#changes + 1] = "count " .. before.count .. " → " .. gem.count end
	if gem.enabled ~= before.enabled then changes[#changes + 1] = gem.enabled and "enabled" or "disabled" end
	if corruptText(gem) ~= before.corrupt then changes[#changes + 1] = before.corrupt .. " → " .. corruptText(gem) end
	if #changes == 0 then return nil, false end
	commit(g)
	return { group = gi, gem = j, level = gem.level, quality = gem.quality },
		name .. " " .. table.concat(changes, ", ")
end, { mutates = true })

local function checkFilters(args)
	local f = {}
	if args.weapon ~= nil then
		if type(args.weapon) ~= "string" or #args.weapon > 40 then error("weapon must be a weapon type name", 0) end
		f.weapon = args.weapon
	end
	if args.maxTier ~= nil then f.maxTier = checkInt(args.maxTier, "maxTier", 1, 40) end
	if args.color ~= nil then f.color = checkInt(args.color, "color", 1, 3) end
	if args.tag ~= nil then
		if type(args.tag) ~= "string" or #args.tag > 40 or not args.tag:match("^[%w %-]+$") then error("tag must be a gem tag", 0) end
		f.tag = args.tag
	end
	if args.keyword ~= nil then
		if type(args.keyword) ~= "string" or #args.keyword > 40 or args.keyword:find("%c") then error("keyword must be a short word", 0) end
		f.keyword = args.keyword
	end
	return next(f) and f or nil
end

-- Choices for the search filters, from the gems the search can return (lists are sorted; tags as {key, label}).
local filterOptionsCache
local function filterOptions()
	if filterOptionsCache then return filterOptionsCache end
	local out = {}
	for _, kind in ipairs({ "skill", "support" }) do
		local weapons, tiers, tags, words = {}, {}, {}, {}
		for _, gem in pairs(build.data.gems) do
			local ge = gem.grantedEffect
			if usableGem(gem) and (ge.support == true) == (kind == "support") and not ge.isLineage then
				for w in pairs(ge.weaponTypes or {}) do weapons[w] = true end
				if (gem.Tier or 0) > 0 then tiers[gem.Tier] = true end
				for _, tag in ipairs(tagList(gem)) do if tag ~= "Support" and tag ~= "Lineage" then tags[tag] = true end end
				for phrase in pairs(descKeywords(ge.description)) do words[phrase] = (words[phrase] or 0) + 1 end
			end
		end
		-- Merge word forms into their base (Stunned/Stunning -> Stun); keep terms used by at least two gems.
		keywordBase = keywordBase or {}
		for phrase, n in pairs(words) do
			local base = baseForm(phrase, words)
			keywordBase[phrase] = base
			if base ~= phrase then words[base] = words[base] + n words[phrase] = nil end
		end
		local kw = {}
		for phrase, n in pairs(words) do if n >= 2 then kw[phrase] = true end end
		local function keys(set) local l = {} for k in pairs(set) do l[#l + 1] = k end table.sort(l) return l end
		out[kind] = { weapons = keys(weapons), tiers = keys(tiers), tags = keys(tags), keywords = keys(kw) }
	end
	filterOptionsCache = out
	return out
end
ctx.register("gemFilterOptions", filterOptions)

ctx.register("searchGems", function(args)
	local limit = math.max(1, math.min(tonumber(args.limit) or 30, 500))
	local support = args.support
	if support ~= nil and type(support) ~= "boolean" then error("'support' must be true or false", 0) end
	local filters = checkFilters(args)
	if filters and filters.keyword then filterOptions() end -- builds keywordBase, which keyword matching uses
	return searchGems(args.q and tostring(args.q) or "", support, limit, filters)
end)

---------------------------------------------------------------- removal impact (read-only)

-- Stat diff if obj[field] were false, from the misc calculator like PoB's own gem-sort tooltip
-- (GemSelectControl.lua:61-96): CALCULATOR-mode calcs read socketGroupList live but never add/remove
-- groups or rewrite saved fields (those are MAIN-only), so flipping the flag and restoring it leaves
-- the build untouched. A MAIN recalc instead would rewrite mainActiveSkill, Thorns groups, displayLabel...
local function impactWithout(obj, field, res)
	local calcFunc, calcBase = build.calcsTab:GetMiscCalculator()
	local old = obj[field]
	obj[field] = false
	local ok, out = pcall(calcFunc, {})
	obj[field] = old
	if not ok then error(out, 0) end
	res.diffs, res.minion = ctx.statDiff(calcBase, out)
	return res
end

ctx.register("gemImpact", function(args)
	local g, gi = findGroup(args.group)
	local gem, j = findGem(g, args.gem)
	local res = { rev = ctx.rev, group = gi, gem = j, name = gemName(gem), diffs = {} }
	if gem.enabled == false then
		res.reason = "gem is disabled"
	elseif g.enabled == false and gi ~= build.mainSocketGroup then
		res.reason = "group is disabled"
	elseif isLockedGem(g, j) then
		res.reason = "granted by " .. tostring(g.source or "an item or passive") .. "; cannot be removed"
	else
		return impactWithout(gem, "enabled", res)
	end
	return res
end)

ctx.register("groupImpact", function(args)
	local g, gi = findGroup(args.group)
	local res = { rev = ctx.rev, group = gi, name = groupName(g), diffs = {} }
	if gi == build.mainSocketGroup then
		-- CalcSetup.lua:2188/2257/2387 calculate the main group even when disabled.
		res.reason = "main skill group (always calculated); use per-gem impact instead"
	elseif g.enabled == false then
		res.reason = "group is disabled"
	else
		return impactWithout(g, "enabled", res)
	end
	return res
end)

---------------------------------------------------------------- gem card and per-skill calcs

local GemTooltip = LoadModule("Classes/GemTooltip")

-- Stand-in for PoB's Tooltip control that records lines instead of drawing them. Text keeps PoB's ^ colour
-- codes; the browser renders them with colorText (textContent only).
local function recordTooltip(fill)
	local lines = {}
	local tt = {}
	function tt:AddLine(size, text)
		if text == nil then return end
		-- Carry a ^x colour onto continuation lines, as Tooltip:AddLine does (src/Classes/Tooltip.lua:176-190).
		local colour
		for line in (tostring(text) .. "\n"):gmatch("([^\n]*)\n") do
			if colour then line = colour .. line end
			for pos, code in line:gmatch("()%^(.)") do
				if code == "x" and line:sub(pos + 2, pos + 7):match("^%x%x%x%x%x%x$") then
					colour = line:sub(pos, pos + 7)
				elseif code == "7" then
					colour = nil
				end
			end
			lines[#lines + 1] = { size = size, text = line }
		end
	end
	function tt:AddSeparator()
		if #lines > 0 and not lines[#lines].sep then lines[#lines + 1] = { sep = true } end
	end
	function tt:AddBuildPlannerNote() end
	fill(tt)
	while #lines > 0 and (lines[#lines].sep or lines[#lines].text == "") do lines[#lines] = nil end
	return lines
end

-- The gem card PoB shows when hovering a gem in the Skills tab (GemSelectControl -> GemTooltip.AddGemTooltip).
-- Quality stats of a skill gem as "current (min - max)", e.g. "Fires +1 (0 - 2) additional Projectiles": current at the
-- gem's effective quality, the range from quality 0 to 20 shifted by the gem's quality corruption and the quality it
-- gets from outside (global modifiers, supports). Negative quality counts as 0. Same idea as PoB's addQualityRangeInfo
-- (GemTooltip.lua:278), which PoB uses only for passive-tree skills.
-- de: the gem's displayEffect when the last calc refreshed it (enabled or main group, CalcSetup.lua:2329), else nil.
local function addQualityRanges(tt, gem, de)
	local ge0 = gem.gemData.grantedEffect
	if ge0.support then return end
	local effective = math.max(0, de and de.quality or gem.quality or 0)
	local external = (de and de.quality or gem.quality or 0) - (gem.quality or 0)
	local shift = (gem.qualityCorrupt or 0) + external
	-- Typed quality is 0-20; older builds can hold more (PoB's default gem quality goes to 23).
	local lo, hi = math.max(0, shift), math.max(0, math.max(20, gem.qualityBase or gem.quality or 0) + shift)
	local header = false
	-- Gemling's "Gem quality grants socketed skills an additional effect" (flag GemlingQuality) adds each gem's
	-- altQualityStats; PoB's calcs and tooltip use them too (CalcSetup.lua:1156, GemTooltip.lua:228), coloured ENCHANTED.
	local gemling = build.calcsTab.mainEnv and build.calcsTab.mainEnv.modDB:Flag(nil, "GemlingQuality")
	for _, ge in ipairs({ ge0, unpack(gem.gemData.additionalGrantedEffects or {}) }) do
		local list = {}
		for _, qs in ipairs(ge.qualityStats or {}) do list[#list + 1] = { qs, colorCodes.MAGIC } end
		if gemling then for _, qs in ipairs(ge.altQualityStats or {}) do list[#list + 1] = { qs, colorCodes.ENCHANTED } end end
		for _, entry in ipairs(list) do
			local qs, colour = entry[1], entry[2]
			local stat, per = qs[1], qs[2]
			local statSet = ge.statSets and (ge.statSets[((qs[3] and qs[3][1]) or 0) + 1] or ge.statSets[1])
			if stat and per and statSet then
				local function describe(q) return q * per ~= 0 and build.data.describeStats({ [stat] = q * per }, statSet.statDescriptionScope, true) or {} end
				local hiLines, loLines, curLines = describe(math.max(hi, 1)), describe(lo), describe(effective)
				if hi == 0 then hiLines = {} end
				for i, line in ipairs(hiLines) do
					local function num(lines) return lines[i] and lines[i]:match("[%+%-]?(%d+%.?%d*)") or "0" end
					local cur, loN = num(curLines), num(loLines)
					line = line:gsub("([%+%-]?)(%d+%.?%d*)", function(sign, hiN)
						local neg = sign == "-" and "-" or ""
						return (tonumber(cur) == 0 and "" or sign) .. cur .. " (" .. (tonumber(loN) == 0 and "0" or neg .. loN) .. " - " .. neg .. hiN .. ")"
					end, 1)
					if not header then
						tt:AddSeparator(10) -- the separator marks the quality section; the card's top part already shows the quality
						header = true
					end
					tt:AddLine(16, colour .. line)
				end
			end
		end
	end
end

ctx.register("gemTooltip", function(args)
	local g, gi = findGroup(args.group)
	local gem, j = findGem(g, args.gem)
	checkExpected(g, gem, args)
	if not gem.gemData then error(gemName(gem) .. " has no gem data to show", 0) end
	-- AddGemTooltip writes a Spectre/Companion's reservation into the shared grantedEffect.levels table
	-- (GemTooltip.lua:143/145), which later calcs read. Put those two fields back afterwards.
	local level = (gem.displayEffect or gem).level
	local saved = {}
	for _, ge in ipairs({ gem.gemData.grantedEffect, unpack(gem.gemData.additionalGrantedEffects or {}) }) do
		local lvl = ge.levels and ge.levels[level]
		if lvl then saved[#saved + 1] = { lvl, lvl.spiritReservationFlat, lvl.spiritReservationPercent } end
	end
	local ok, lines = pcall(recordTooltip, function(tt) GemTooltip.AddGemTooltip(tt, build, gem) addQualityRanges(tt, gem, (g.enabled ~= false or gi == build.mainSocketGroup) and gem.displayEffect or nil) end)
	for _, s in ipairs(saved) do s[1].spiritReservationFlat, s[1].spiritReservationPercent = s[2], s[3] end
	if not ok then error(lines, 0) end
	return { rev = ctx.rev, group = gi, gem = j, name = gemName(gem), lines = lines }
end)

-- The offence sections of PoB's Calcs tab (Modules/CalcSections.lua) for one skill group, rendered with the same
-- flag checks (CalcsTab:CheckFlag) and cell formatter (formatCalcStr) the Calcs tab draws with.
-- PoB computes these in a separate "CALCS" pass for calcsTab.input.skill_number, using the Calcs tab's own
-- selections (the *Calcs fields below). Here that pass runs for the requested group with the main-skill choices
-- (active skill, stat set, part, minion...) copied into those fields, and is then thrown away: the selection
-- fields, skill_number and env are all put back, so the build is unchanged.
local GROUP_CALCS = { mainActiveSkillCalcs = "mainActiveSkill", displaySkillListCalcs = false }
local GEM_CALCS = { -- CalcSetup.lua / CalcActiveSkill.lua read these in CALCS mode
	statSetCalcs = "statSet", skillPartCalcs = "skillPart", skillMineCountCalcs = "skillMineCount",
	skillStageCountCalcs = "skillStageCount", skillMinionCalcs = "skillMinion", skillMinionItemSetCalcs = "skillMinionItemSet",
	skillMinionSkillCalcs = "skillMinionSkill", skillMinionSkillStatSetIndexLookupCalcs = "skillMinionSkillStatSetIndexLookup",
}

local function snapshotCalcsFields()
	local saved = {}
	for _, grp in ipairs(build.skillsTab.socketGroupList) do
		local vals = {}
		for f in pairs(GROUP_CALCS) do vals[f] = { grp[f] } end
		saved[#saved + 1] = { grp, vals }
		for _, gem in ipairs(grp.gemList) do
			local gv = {}
			for f in pairs(GEM_CALCS) do gv[f] = { gem[f] } end
			saved[#saved + 1] = { gem, gv }
		end
	end
	return function()
		for _, e in ipairs(saved) do
			for f, v in pairs(e[2]) do e[1][f] = v[1] end
		end
	end
end

local function copyMainChoices(g)
	g.mainActiveSkillCalcs = g.mainActiveSkill
	for _, gem in ipairs(g.gemList) do
		for f, from in pairs(GEM_CALCS) do
			local v = gem[from]
			gem[f] = type(v) == "table" and copyTable(v) or v
		end
	end
end

ctx.register("skillCalcs", function(args)
	local g, gi = findGroup(args.group)
	checkExpected(g, nil, args)
	local ct = build.calcsTab
	local savedNum, savedEnv, savedOut = ct.input.skill_number, ct.calcsEnv, ct.calcsOutput
	local restoreFields = snapshotCalcsFields()
	local ok, res = pcall(function()
		ct.input.skill_number = gi
		copyMainChoices(g)
		local env = ct.calcs.buildOutput(build, "CALCS")
		ct.calcsEnv = env -- CheckFlag reads it
		-- Always the player: the Calcs tab's "show minion" toggle is not offered here.
		local actor = env.player
		local ms = actor.mainSkill
		local out = { rev = ctx.rev, group = gi, name = groupName(g), sections = {} }
		if not ms or not ms.activeEffect then
			out.reason = "no active skill to calculate"
			return out
		end
		out.skill = ct.calcs.getActiveSkillDisplayName(ms)
		if g.enabled == false and gi ~= build.mainSocketGroup then out.note = "group is disabled; PoB still calculates it here" end
		for _, section in ipairs(ct.sectionList) do
			if section.colour == colorCodes.OFFENCE and ct:CheckFlag(section, actor) then
				local subs = {}
				for _, subSec in ipairs(section.subSection) do
					local rows = {}
					for _, rowData in ipairs(subSec.data) do
						if ct:CheckFlag(rowData, actor) then
							local cells, any = {}, false
							for c, colData in ipairs(rowData) do
								local text = ""
								if colData.format and ct:CheckFlag(colData, actor) then
									text = formatCalcStr(colData.format, actor, colData)
									any = any or text:match("%S") ~= nil
								end
								cells[c] = text
							end
							if any then rows[#rows + 1] = { label = rowData.label, color = rowData.color, cells = cells } end
						end
					end
					if #rows > 0 then
						subs[#subs + 1] = {
							label = subSec.label,
							extra = subSec.data.extra and formatCalcStr(subSec.data.extra, actor) or nil,
							collapsed = subSec.defaultCollapsed == true,
							rows = rows,
						}
					end
				end
				if #subs > 0 then out.sections[#out.sections + 1] = { id = section.id, subs = subs } end
			end
		end
		return out
	end)
	ct.input.skill_number, ct.calcsEnv, ct.calcsOutput = savedNum, savedEnv, savedOut
	restoreFields()
	if not ok then error(res, 0) end
	return res
end)

---------------------------------------------------------------- state

-- Same strings as buildMode:InsertItemWarnings (Build.lua:2524-2537), deduped (socketLimitWarning repeats labels).
local function skillWarnings()
	local out, seen = {}, {}
	local function add(s) if not seen[s] then seen[s] = true out[#out + 1] = s end end
	local env = build.calcsTab and build.calcsTab.mainEnv
	local w = env and env.itemWarnings
	if not w then return out end
	for _, label in ipairs(w.socketLimitWarning or {}) do
		add("You have too many gems in your " .. label .. " socket group")
	end
	for _, x in ipairs(w.lineageSupportGemLimitWarning or {}) do
		add("You have too many " .. x[1] .. " lineage support gems allocated. Max allowed is " .. x[2] .. "."
			.. (x[3] and (" Locations: " .. table.concat(x[3], ", ")) or ""))
	end
	for _, x in ipairs(w.gemGroupCountWarning or {}) do
		add("You have too many gem groups allocated. Max allowed is " .. x[1] .. ". You have " .. x[2] .. " non-item/non-granted gem groups allocated.")
	end
	return out
end

ctx.provideState("skills", function()
	local t = build.skillsTab
	local calcs = build.calcsTab.calcs
	local groups = {}
	for gi, g in ipairs(t.socketGroupList) do
		local gems = {}
		for j, gem in ipairs(g.gemList) do
			local ge = grantedEffectOf(gem)
			local lvl = ge and ge.levels[gem.level]
			gems[j] = {
				index = j, name = gemName(gem), gemId = gem.gemData and gem.gemData.id, -- gem.gemId is nil for skillId/generated gems
				level = gem.level, quality = gem.quality or 0, enabled = gem.enabled ~= false, count = gem.count or 1,
				corrupted = gem.corrupted == true, corruptLevel = gem.corruptLevel or 0,
				support = (ge and ge.support) == true, color = colorHex(gem.color),
				errMsg = gem.errMsg, locked = isLockedGem(g, j), reqLevel = gem.reqLevel,
				spirit = lvl and lvl.spiritReservationFlat or nil,
				tier = ge and ge.support and not ge.isLineage and gem.gemData and gem.gemData.Tier or nil,
				lineage = (ge and ge.support and ge.isLineage) == true,
				-- Quality: base typed by the user, Vaal quality change, and quality from outside the gem
				-- (global modifiers such as Gemling's, supports) that PoB's calc adds (displayEffect.quality).
				qualityBase = gem.qualityBase or gem.quality or 0, qualityCorrupt = gem.qualityCorrupt or 0,
				-- Level the calcs use, split like PoB's gem tooltip (GemTooltip.lua:69-102): typed level, corruption,
				-- "+X to Level of ... Skills" from gear/tree (GemProperty level mods) and levels from supports.
				levelTotal = (function()
					local de = (g.enabled ~= false or gi == build.mainSocketGroup) and gem.displayEffect or nil
					local corrupt = gem.corruptLevel or 0
					return math.max(de and de.level or 0, (gem.level or 0) + corrupt)
				end)(),
				levelGlobal = (function()
					local de = (g.enabled ~= false or gi == build.mainSocketGroup) and gem.displayEffect or nil
					local n = 0
					for _, prop in ipairs(de and de.gemPropertyInfo or {}) do
						if prop.value and prop.value.key == "level" and prop.value.value then n = n + prop.value.value end
					end
					return n
				end)(),
				-- displayEffect is only refreshed for enabled or main groups (CalcSetup.lua:2329); otherwise it is stale.
				qualityExternal = (g.enabled ~= false or gi == build.mainSocketGroup) and gem.displayEffect and gem.displayEffect.quality
					and (gem.displayEffect.quality - (gem.quality or 0)) or 0,
			}
		end
		local active = {}
		for k, as in ipairs(g.displaySkillList or {}) do active[k] = calcs.getActiveSkillDisplayName(as) end
		groups[gi] = {
			index = gi, label = g.label or "", displayLabel = groupName(g),
			enabled = g.enabled ~= false, includeInFullDPS = g.includeInFullDPS == true,
			weaponSet = t:GetSocketGroupWeaponSetLabel(g),
			weaponSetLocked = (t:IsSocketGroupWeaponSetLocked(g) or g.forcedBoth) and true or false,
			generated = g.source ~= nil, source = g.source, isMain = gi == build.mainSocketGroup,
			activeSkills = active, gems = gems,
		}
	end
	return { mainSocketGroup = build.mainSocketGroup, groups = groups, warnings = skillWarnings() }
end)
