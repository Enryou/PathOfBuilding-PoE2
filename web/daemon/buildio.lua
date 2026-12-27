-- Build import/export (PoB build codes and raw XML) and starting a new build.
local ctx = ...
local dkjson = require("dkjson")

local MAX_INPUT = 2 * 1024 * 1024
local MAX_XML = 8 * 1024 * 1024
local MAX_TAG = 64 * 1024
-- Upper bound on the work xml.lua may spend on text between tags (cost model in checkXML). Measured at
-- 4-33 ns per unit, so at most about 1 s of parsing; a 26 KB real build uses ~47k units.
local XML_WORK_BUDGET = 3e7 -- verify this: calibrated on one machine

local function describe()
	local spec = build.spec
	local asc = spec.curAscendClassName
	return string.format("%s%s level %d", spec.curClassName or "?",
		(asc and asc ~= "None") and (" " .. asc) or "", build.characterLevel or 0)
end

-- Same encoding as ImportTab (src/Classes/ImportTab.lua:136): zlib, then URL-safe base64.
local function encodeCode(xml)
	local deflated = assert(Deflate(xml))
	return (common.base64.encode(deflated):gsub("+", "-"):gsub("/", "_"))
end

local function badXML(what) error("not a valid PoB build: " .. what, 0) end

-- '&' must start a short entity (&amp; &#39; ...): xml.lua's gsub("&(.-);") scans to the next ';' from every '&'.
local function checkEntities(text)
	local a = text:find("&", 1, true)
	while a do
		if not text:sub(a, a + 9):find("^&#?%w+;") then badXML("'&' that does not start an entity like &amp;") end
		a = text:find("&", a + 1, true)
	end
end

-- Upstream runtime/lua/xml.lua parses with backtracking Lua patterns, so a small build code can inflate to XML
-- that takes it minutes to hours (CWE-400/1333): unterminated comments (xml.lua:36), word runs inside tags
-- (parseAttribs, :27) or a '<' with no '>' (:52), and whitespace runs in text (the "^%s*([^<]-)%s*<" prefix of
-- :42/:52, cubic in the whitespace before a tag because the CDATA attempt fails on every normal tag).
-- This pass is linear: it strips comments, accepts only the tag shapes PoB writes
-- (<name attr="value" ...> with no '<' or '>' inside values), and charges the text between tags against a
-- work budget. Returns the XML to load (comments and anything after the last tag removed).
local function checkXML(s, budget)
	budget = budget or XML_WORK_BUDGET
	if #s > MAX_XML then badXML("the build XML is larger than 8 MB") end
	-- Strip comments the way xml.lua does (each <!-- up to the first --> after it), without rescanning.
	if s:find("<!--", 1, true) then
		local parts, p = {}, 1
		while true do
			local a = s:find("<!--", p, true)
			if not a then break end
			local b = s:find("-->", a + 4, true)
			if not b then badXML("unterminated <!-- comment") end
			parts[#parts + 1] = s:sub(p, a - 1)
			p = b + 3
		end
		parts[#parts + 1] = s:sub(p)
		s = table.concat(parts)
	end
	local work, p, last = 0, 1, 0
	while true do
		local lt = s:find("<", p, true)
		if not lt then break end
		-- Text before the tag. Cost model of the two anchored matches xml.lua tries here:
		-- (leading whitespace + 1) * (leading^2 / 2 + text length + inner whitespace runs^2 / 2).
		local text = s:sub(p, lt - 1)
		if text ~= "" then
			checkEntities(text)
			local lead = #(text:match("^%s*"))
			local inner, q = #text, lead + 1
			while true do
				local a, b = text:find("%s+", q)
				if not a then break end
				inner = inner + (b - a + 1) * (b - a + 1) / 2
				q = b + 1
			end
			work = work + (lead + 1) * (lead * lead / 2 + inner)
			if work > budget then badXML("too much whitespace between tags") end
		end
		-- The tag: <name, <?name or </name, then attr="value" pairs, then optional ? or / and '>'.
		local _, e = s:find("^<[%?/]?[%w:]+", lt)
		if not e then badXML("unsupported markup at byte " .. lt) end -- also CDATA, DOCTYPE, leftover <!--
		p = e + 1
		while true do
			local _, ae, quote = s:find("^%s+%w+=([\"'])", p)
			if not ae then break end
			local ve = s:find(quote, ae + 1, true)
			if not ve then badXML("unterminated attribute value at byte " .. ae) end
			local value = s:sub(ae + 1, ve - 1)
			if value:find("[<>]") then badXML("'<' or '>' inside an attribute value at byte " .. ae) end
			checkEntities(value)
			p = ve + 1
		end
		local _, te = s:find("^%s*[%?/]?>", p)
		if not te then badXML("malformed tag at byte " .. lt) end
		if te - lt > MAX_TAG then badXML("a tag is longer than 64 KB") end
		p, last = te + 1, te
	end
	return s:sub(1, last), work
end

local function decodeInput(code)
	if type(code) ~= "string" then error("code must be a string (a PoB build code or build XML)", 0) end
	if #code > MAX_INPUT then error("input is too large (max 2 MB)", 0) end
	code = ctx.trim(code)
	if code == "" then error("paste a PoB build code or build XML", 0) end
	local xml
	if code:sub(1, 1) == "<" then
		xml = code
	else
		if code:match("^%a+://") then
			error("links are fetched by the web server (pobb.in and poe.ninja only); here, paste the build code itself", 0)
		end
		code = code:gsub("%s", "")
		if not code:match("^[%w%-_+/=]+$") then error("not a valid PoB code (unexpected characters)", 0) end
		local err
		xml, err = Inflate(common.base64.decode((code:gsub("-", "+"):gsub("_", "/"))), MAX_XML)
		if not xml or xml == "" then error("not a valid PoB code (" .. tostring(err or "empty") .. ")", 0) end
	end
	if not xml:find("<PathOfBuilding2", 1, true) then
		if xml:find("<PathOfBuilding", 1, true) then
			error("this looks like a Path of Exile 1 build; only PoE2 (PathOfBuilding2) builds can be loaded", 0)
		end
		error("not a valid PoB code: no <PathOfBuilding2> build data inside", 0)
	end
	ctx.checkLines(xml, "build data")
	return (checkXML(xml))
end

ctx.register("importCode", function(args)
	local xml = decodeInput(args.code)
	if type(args.name) == "string" and #args.name > 1000 then error("name is too long (max 100 characters)", 0) end
	local name = type(args.name) == "string" and ctx.trim(args.name) or ""
	if name == "" then name = "Imported build" end
	if #name > 100 then error("name is too long (max 100 characters)", 0) end
	-- Set by the server for pobb.in / poe.ninja links. PoB drops links of 100+ chars (ImportTab:Save).
	local importLink = type(args.importLink) == "string" and #args.importLink < 100 and args.importLink or nil
	local prevName = build.buildName
	local ok, err = pcall(ctx.loadXML, xml, name)
	if not ok then
		-- Build:Init sets buildName before parsing (src/Modules/Build.lua:36), and the framework's
		-- rollback reloads with the current name, so put the old name back first.
		build.buildName = prevName
		-- PoB's error prompt ends with its version and "Press Enter/Escape..." lines (src/Launch.lua:384).
		local msg = tostring(err)
		msg = (msg:match("^(.-)\n+v%d+%.%d+[^\n]*\nPress") or msg):gsub("^Error:%s*", "")
		error("could not load the build: " .. msg, 0)
	end
	-- Same effect as passing it to Build:Init: ImportTab:Save writes build.importLink into the XML,
	-- and every later load (undo, restart) restores it from there (src/Modules/Build.lua:2716).
	if importLink then build.importLink = importLink end
	ctx.recalc()
	return { buildName = name, importLink = build.importLink },
		string.format("Imported build '%s' (%s)%s", name, describe(), importLink and (" from " .. importLink) or "")
end, { mutates = true })

ctx.register("exportCode", function()
	local xml = ctx.saveXML()
	return { code = encodeCode(xml), xmlBytes = #xml }
end)

ctx.register("exportXML", function()
	return { xml = ctx.saveXML() }
end)

ctx.register("newBuild", function()
	newBuild()
	return { buildName = build.buildName }, "Started a new build"
end, { mutates = true })

-- In-game build planner (.build files) through PoB's own exporter (src/Modules/BuildExportPoE2.lua).
-- The daemon only returns the JSON text; the browser downloads it and the player drops it into
-- Documents/My Games/Path of Exile 2/BuildPlanner, so no file path ever comes from a request.
local MAX_PLANNER_TEXT = { name = 100, author = 100, description = 4000 }
local plannerExport

local function planner()
	plannerExport = plannerExport or LoadModule("Modules/BuildExportPoE2")
	return plannerExport
end

local function plannerLoadouts()
	local list = {}
	for _, l in ipairs(planner().GetLoadouts(build)) do
		local spec = build.treeTab.specList[l.specIndex]
		list[#list + 1] = { name = l.name, label = l.fileName, fileName = l.fileName, specIndex = l.specIndex,
			skillSetId = l.skillSetId, itemSetId = l.itemSetId, treeVersion = spec and spec.treeVersion }
	end
	if #list == 0 then
		-- Set names that don't pair up into loadouts: offer the sets currently active, like PoB's
		-- "Export Selected Sets" with its default picks.
		local spec = build.treeTab.specList[build.treeTab.activeSpec]
		list[1] = { name = "Current sets", label = "Current sets", fileName = "Current sets",
			specIndex = build.treeTab.activeSpec, skillSetId = build.skillsTab.activeSkillSetId,
			itemSetId = build.itemsTab.activeItemSetId, treeVersion = spec and spec.treeVersion }
	end
	for i, l in ipairs(list) do l.index = i end
	return list
end

local function plannerText(args, key)
	local v = args[key]
	if v == nil then return nil end
	if type(v) ~= "string" then error(key .. " must be a string", 0) end
	if #v > MAX_PLANNER_TEXT[key] * 4 then error(key .. " is too long", 0) end
	v = ctx.trim(v)
	if key ~= "description" and v:find("%c") then error(key .. " must be one line without control characters", 0) end
	if key == "description" then ctx.checkLines(v, key) end
	-- Count UTF-8 characters (bytes that are not continuation bytes), as the browser's maxlength does for these.
	local chars = select(2, v:gsub("[^\128-\191]", ""))
	if chars > MAX_PLANNER_TEXT[key] then error(string.format("%s is too long (max %d characters)", key, MAX_PLANNER_TEXT[key]), 0) end
	return v ~= "" and v or nil
end

ctx.register("buildPlannerLoadouts", function()
	return { loadouts = plannerLoadouts() }
end)

-- args: loadout = an index from buildPlannerLoadouts, or "*" for all (PoB refuses "*" when two loadouts share a file name); name, author, description (optional);
-- generatedItemText (default true): items without a slot note get PoB's generated mod summary as their in-game note.
-- PoB's exporter (BuildExportPoE2.lua buildSkills) writes one skill per socket group: the group's main skill with
-- the group's supports. Two cases lose skill gems there:
--  - the main skill is one a support grants (e.g. Quill Burst's triggered skill): that support is exported as the
--    skill and the group's real skill gem (Rapid Assault) is dropped;
--  - groups with more than one skill gem (Cast on Block + Detonate Dead) keep only the main one.
-- For the export only, point such groups at their first real skill gem and give every other skill gem its own
-- group. Returns a function that puts the skill set back.
local function isSupportGem(gem) return gem.gemData and gem.gemData.grantedEffect.support end
local function isSkillGem(gem)
	local ge = gem.gemData and gem.gemData.grantedEffect
	return gem.enabled ~= false and ge and not ge.support and not ge.hideFromSideBar and gem.gemData.gameId ~= nil
end
local function prepareSkillsForPlanner(skillSetId)
	local skillSet = build.skillsTab.skillSets[skillSetId]
	if not skillSet or not skillSet.socketGroupList then return function() end end
	local list = skillSet.socketGroupList
	local saved, added = {}, {}
	for gi = #list, 1, -1 do
		local g = list[gi]
		if g.enabled ~= false and g.gemList then
			-- The exporter's choice: displaySkillList[main] (active set) or the main-th gem with a non-support effect.
			local idx = tonumber(g.mainActiveSkill) or 1
			-- activeSkillGems(group) in the exporter: one entry per gem effect that isn't a support.
			local effectGems = {}
			for _, gem in ipairs(g.gemList) do
				if gem.enabled and (gem.gemData or gem.grantedEffect) then
					for _, ge in ipairs(gem.gemData and gem.gemData.grantedEffectList or { gem.grantedEffect }) do
						if not ge.support and not ge.hideFromSideBar then effectGems[#effectGems + 1] = gem end
					end
				end
			end
			local chosen
			if g.displaySkillList then
				local s = g.displaySkillList[idx]
				chosen = s and s.activeEffect.srcInstance
			else
				chosen = effectGems[idx]
			end
			local main
			for _, gem in ipairs(g.gemList) do if isSkillGem(gem) then main = main or gem end end
			if chosen and isSupportGem(chosen) and main then
				saved[#saved + 1] = { g, g.mainActiveSkill, g.displaySkillList }
				g.displaySkillList = nil -- the exporter then picks activeSkillGems(group)[main]: our real skill gem
				local pos = 1
				for i, gem in ipairs(effectGems) do if gem == main then pos = i break end end
				g.mainActiveSkill = pos
				chosen = main
			end
			chosen = chosen or main
			for _, gem in ipairs(g.gemList) do
				if gem ~= chosen and isSkillGem(gem) then
					local extra = { enabled = true, label = "", gemList = { gem }, mainActiveSkill = 1 }
					table.insert(list, gi + 1, extra)
					added[#added + 1] = extra
				end
			end
		end
	end
	return function()
		for _, e in ipairs(added) do
			for i, g in ipairs(list) do if g == e then table.remove(list, i) break end end
		end
		for _, s in ipairs(saved) do s[1].mainActiveSkill, s[1].displaySkillList = s[2], s[3] end
	end
end

ctx.register("exportBuildPlanner", function(args)
	args = type(args) == "table" and args or {}
	if args.loadout ~= "*" and (type(args.loadout) ~= "number" or args.loadout % 1 ~= 0) then
		error("loadout must be an index from buildPlannerLoadouts or \"*\"", 0)
	end
	if args.generatedItemText ~= nil and type(args.generatedItemText) ~= "boolean" then error("generatedItemText must be true or false", 0) end
	local name = plannerText(args, "name") or (build.buildName ~= "" and build.buildName) or "Unnamed"
	local meta = { author = plannerText(args, "author"), description = plannerText(args, "description"),
		useGeneratedItemText = args.generatedItemText ~= false }
	local loadouts = plannerLoadouts()
	local picked = loadouts
	if args.loadout ~= "*" then
		if not loadouts[args.loadout] then error(string.format("no loadout %d (there are %d)", args.loadout, #loadouts), 0) end
		picked = { loadouts[args.loadout] }
	end
	local files, seen = {}, {}
	for _, l in ipairs(picked) do
		-- Same file names as PoB's "Export All Loadouts": "<build> - <loadout> [1.0].build".
		local fileName = planner().LoadoutPath(planner().BuildPath(name, nil, ""), l.fileName, l.treeVersion)
		if seen[fileName:lower()] then error("two loadouts export to the same file name: " .. fileName, 0) end
		seen[fileName:lower()] = true
		meta.name = string.format("%s - %s", name, l.name)
		local restore = prepareSkillsForPlanner(l.skillSetId)
		local ok, json, err = pcall(planner().Export, build, meta, l)
		restore()
		if not ok then error("export failed: " .. tostring(json), 0) end
		if not json then error("export failed: " .. tostring(err), 0) end
		files[#files + 1] = { loadout = l.name, fileName = fileName, json = json }
	end
	return { files = files }
end)

-- Import an in-game build planner file through PoB's own importer (BuildExportPoE2.ImportTree/ImportSkills), as a new
-- build. args.json is the file's text (never a path); args.name is used when the file has no name.
-- The format has no character level, and items only as text hints, which PoB's importer ignores.
local MAX_PLANNER_FILE = 512 * 1024 -- real files are ~16 KB
local MAX_PLANNER_SKILLS = 200 -- each one becomes a socket group that gets calculated
local MAX_PLANNER_GEMS = 400 -- skills and supports together; thousands would keep PoB calculating for minutes

local function checkPlanner(t)
	if type(t) ~= "table" or (type(t.passives) ~= "table" and type(t.skills) ~= "table") then
		error("not an in-game build planner file (.build): no passives or skills inside", 0)
	end
	for _, p in ipairs(type(t.passives) == "table" and t.passives or {}) do
		local set = type(p) == "table" and p.weapon_set ~= nil and (tonumber(p.weapon_set) or -1) or 0
		if set ~= 0 and set ~= 1 and set ~= 2 then error("not a valid .build file: weapon_set must be 0, 1 or 2", 0) end
	end
	local skills = type(t.skills) == "table" and t.skills or {}
	if #skills > MAX_PLANNER_SKILLS then error("the .build file has too many skills (max " .. MAX_PLANNER_SKILLS .. ")", 0) end
	local gems = #skills
	for _, skill in ipairs(skills) do
		if type(skill) == "table" and type(skill.support_skills) == "table" then gems = gems + #skill.support_skills end
	end
	if gems > MAX_PLANNER_GEMS then error("the .build file has too many gems (max " .. MAX_PLANNER_GEMS .. ")", 0) end
end

local function plannerName(v)
	v = type(v) == "string" and ctx.trim(v) or ""
	return v ~= "" and #v <= 100 and not v:find("%c") and v or nil
end

-- PoB's ImportTree reads an attribute choice written in words ("Allocate Dexterity") as lower case, which never matches
-- the option name "Dexterity", so those nodes all become Strength (BuildExportPoE2.lua recommendedAttribute). Its colour
-- form (<rgb(...)>) works. Set the choices written in words here, and drop the hint PoB then left behind as a note.
local function applyAttributeChoices(spec, passives)
	for _, p in ipairs(type(passives) == "table" and passives or {}) do
		local text = type(p) == "table" and type(p.additional_text) == "string" and p.additional_text or ""
		local lower = text:lower()
		local word = not lower:find("<rgb(", 1, true) and (lower:match("strength") or lower:match("dexterity") or lower:match("intelligence"))
		local id = word and spec.tree.nodeIdByStringId[p.id]
		if id and spec.allocNodes[id] then
			local name = word:gsub("^%l", string.upper)
			local index = spec:GetAttributeIndexForNodeId(id, name)
			if index > 0 then
				spec:SwitchAttributeNode(id, index)
				spec:ReplaceNode(spec.nodes[id], spec.hashOverrides[id])
				if text == "Allocate " .. name then spec.nodeNotes[id] = nil end
			end
		end
	end
end

ctx.register("importBuildPlanner", function(args)
	if type(args.json) ~= "string" then error("json must be a string (the text of a .build file)", 0) end
	if #args.json > MAX_PLANNER_FILE then error("the .build file is too large (max 512 KB)", 0) end
	local ok, t = pcall(dkjson.decode, args.json)
	checkPlanner(ok and t or nil)
	local name = plannerName(t.name) or plannerName(args.name) or "Imported build"

	-- Classes that share a start node can't be told apart, so PoB prefers the class of the open build.
	local classId = build.spec.curClassId
	loadBuildFromXML(nil, name)
	local spec, skillsTab = build.spec, build.skillsTab
	spec:SelectClass(classId)
	local unknownNodes, disconnected, foundAscendancy = planner().ImportTree(spec, t)
	applyAttributeChoices(spec, t.passives)
	local unknownGems = planner().ImportSkills(skillsTab, skillsTab.skillSets[skillsTab.activeSkillSetId], t)
	ctx.recalc()
	-- Autosave, undo and restart load this XML without decodeInput's checks, so the file's texts must pass them here.
	local xml = ctx.saveXML()
	ctx.checkLines(xml, "the .build file")
	checkXML(xml)

	-- Same warnings as PoB (ImportTab:ImportBuildPlannerTree/Skills).
	local messages = {}
	if not foundAscendancy then
		messages[#messages + 1] = string.format("%s, so the class was guessed from the tree as %s.",
			t.ascendancy and "The ascendancy is unknown" or "The file has no ascendancy", spec.curClassName)
	end
	if #unknownNodes > 0 then messages[#messages + 1] = #unknownNodes .. " unknown passive(s) were skipped." end
	if disconnected > 0 then messages[#messages + 1] = disconnected .. " passive(s) not connected to the class start were skipped." end
	if #unknownGems > 0 then messages[#messages + 1] = #unknownGems .. " unknown gem(s) were skipped." end
	return { buildName = name, messages = messages }, string.format("Imported .build file '%s' (%s)", name, describe())
end, { mutates = true })
