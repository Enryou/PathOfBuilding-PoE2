-- Stats sidebar, build meta (class/level/points) and main skill selection.
local ctx = ...

local function plain(s) return StripEscapes(tostring(s or "")) end

-- Turn a user value (number, numeric string or label) into an index of `labels`.
-- Accepts an exact label (case-insensitive) or a unique substring.
local function resolveIndex(value, labels, what)
	local n = tonumber(value)
	if n then
		if n % 1 == 0 and labels[n] then return n end
	elseif type(value) == "string" and value ~= "" then
		local want = value:lower()
		local partial = {}
		for i, label in ipairs(labels) do
			if label:lower() == want then return i end
			if label:lower():find(want, 1, true) then partial[#partial + 1] = i end
		end
		if #partial == 1 then return partial[1] end
	end
	local choices = {}
	for i, label in ipairs(labels) do choices[i] = i .. " " .. label end
	error(string.format("unknown %s '%s'; choose one of: %s", what, tostring(value), #choices > 0 and table.concat(choices, ", ") or "(none)"), 0)
end

---------------------------------------------------------------- meta
ctx.provideState("meta", function()
	local spec = build.spec
	local out = build.calcsTab.mainOutput or {}
	local used, ascUsed, _, _, ws1, ws2 = spec:CountAllocNodes()
	local classes = {}
	for id, class in pairs(spec.tree.classes) do
		local asc = {}
		-- class.classes[0] is "None"; the browser adds its own "No ascendancy" option.
		for i = 1, #class.classes do asc[i] = { id = i, name = class.classes[i].name } end
		classes[#classes + 1] = { id = id, name = class.name, ascendancies = asc }
	end
	table.sort(classes, function(a, b) return a.name < b.name end)
	return {
		buildName = build.buildName,
		className = spec.curClassName,
		classId = spec.curClassId,
		ascendClassName = spec.curAscendClassName,
		ascendClassId = spec.curAscendClassId,
		level = build.characterLevel,
		levelAuto = build.characterLevelAutoMode and true or false,
		treeVersion = spec.treeVersion,
		classes = classes,
		-- Same arithmetic as EstimatePlayerProgress (src/Modules/Build.lua:1027-1059).
		pointsUsed = used - math.min(ws1, ws2),
		pointsMax = 99 + build.maxWeaponSets + (out.ExtraPoints or 0),
		ascPointsUsed = ascUsed,
		ascPointsMax = 8,
		ws1 = ws1,
		ws2 = ws2,
		wsMax = build.maxWeaponSets + (out.PassivePointsToWeaponSetPoints or 0),
		act = build.Act,
	}
end)

---------------------------------------------------------------- sidebar stats
-- The statBox rows don't record which displayStats entry produced them, so replay the
-- conditions of AddDisplayStatList (src/Modules/Build.lua:2375-2470) to list, in order,
-- the entries that emit a normal stat row (the rows that carry actorName).
local function emittedStats(statList, actor)
	local list = {}
	if not actor then return list end
	local output = actor.output
	local flags = actor.mainSkill.activeEffect.statSet.skillFlags
	for _, sd in ipairs(statList) do
		if sd.stat and sd.stat ~= "SkillDPS" and not sd.hideStat and (not sd.flag or flags[sd.flag]) then
			local v = output[sd.stat]
			if v and sd.childStat then v = type(v) == "table" and v[sd.childStat] or nil end
			if v and ((sd.condFunc and sd.condFunc(v, output)) or (not sd.condFunc and v ~= 0)) then
				list[#list + 1] = { sd = sd, v = v }
			end
		end
	end
	return list
end

-- First number in a formatted sidebar value ("1,369.0^x808080 (+5%)" -> 1369).
local function parseValue(s)
	local num = plain(s):gsub(",", ""):match("^%s*([%-%+]?[%d%.]+)")
	return tonumber(num)
end

ctx.provideState("stats", function()
	local env = build.calcsTab.mainEnv
	local emitted = {
		player = emittedStats(build.displayStats, env.player),
		minion = emittedStats(build.minionDisplayStats, env.minion),
	}
	local cursor = { player = 1, minion = 1 }
	local rows, seen = {}, {}
	local function uniqueKey(key)
		local k, n = key, 1
		while seen[k] do n = n + 1 k = key .. "#" .. n end
		seen[k] = true
		return k
	end
	for _, line in ipairs(build.controls.statBox.list) do
		if not line[1] then
			rows[#rows + 1] = { gap = true }
		elseif line[2] and line.actorName then
			local actor = line.actorName
			local list = emitted[actor]
			-- Advance to the next emitted entry whose label matches this row.
			local entry
			for i = cursor[actor], #list do
				local sd = list[i].sd
				if line[1] == (sd.color or "^7") .. sd.label .. ":" then
					entry = list[i]
					cursor[actor] = i + 1
					break
				end
			end
			local key
			if entry then
				key = entry.sd.stat .. (entry.sd.childStat and ("." .. entry.sd.childStat) or "")
			else
				key = line.breakdown or plain(line[1])
			end
			if actor == "minion" then key = "Minion:" .. key end
			rows[#rows + 1] = {
				label = (line[1]:gsub(":$", "")),
				value = line[2],
				key = uniqueKey(key),
				num = entry and type(entry.v) == "number" and entry.v or parseValue(line[2]),
				lowerIsBetter = entry and entry.sd.lowerIsBetter or nil,
				actor = actor,
			}
		elseif line[2] then
			-- Full DPS per-skill rows and label-only rows (Build.lua:2391-2412, 2482-2485).
			rows[#rows + 1] = {
				label = (line[1]:gsub(":$", "")),
				value = line[2],
				key = uniqueKey("Row:" .. plain(line[1]):gsub(":$", "")),
				num = parseValue(line[2]),
				actor = "player",
			}
		else
			-- label/value duplicate the text so clients that only know stat rows still render it.
			rows[#rows + 1] = { text = line[1], align = line.align, label = line[1], value = "" }
		end
	end
	for _, w in ipairs(build.controls.warnings.lines or {}) do
		rows[#rows + 1] = { warn = w }
	end
	return rows
end)

---------------------------------------------------------------- main skill
-- The sidebar dropdowns are refreshed on every OnFrame (Build.lua:1416, RefreshSkillSelectControls
-- at 2059), so after a recalc their lists and selIndex describe the current main skill.
local function optionList(control)
	local list = {}
	for i, item in ipairs(control.list) do
		list[i] = { index = i, label = plain(type(item) == "table" and item.label or item) }
	end
	return list
end
local function labelsOf(list)
	local labels = {}
	for i, item in ipairs(list) do labels[i] = item.label end
	return labels
end

local function mainSkillState()
	local groups = {}
	for i, g in ipairs(build.skillsTab.socketGroupList) do
		groups[i] = { index = i, label = plain(g.displayLabel or ("Group " .. i)) }
	end
	local st = { groups = groups, group = build.mainSocketGroup }
	if #groups == 0 then return st end
	local c = build.controls
	if c.mainSkill.shown then
		st.skills = optionList(c.mainSkill)
		st.skill = c.mainSkill.selIndex
	end
	if c.statSet.shown then
		st.parts = optionList(c.statSet)
		st.part = c.statSet.selIndex
	end
	if c.mainSkillMinionSkill.shown then
		st.minionSkills = optionList(c.mainSkillMinionSkill)
		st.minionSkill = c.mainSkillMinionSkill.selIndex
	end
	return st
end
ctx.provideState("mainSkill", mainSkillState)

local function markChanged()
	build.modFlag = true
	build.buildFlag = true
	ctx.recalc()
end

local function mainSrcInstance()
	local g = build.skillsTab.socketGroupList[build.mainSocketGroup]
	local active = g.displaySkillList and g.displaySkillList[g.mainActiveSkill or 1]
	if not active then error("the main skill group has no active skill", 0) end
	return active.activeEffect
end

ctx.register("setMainSkill", function(args)
	local groupList = build.skillsTab.socketGroupList
	if #groupList == 0 then error("there are no skill groups yet", 0) end
	local before = mainSkillState()
	if args.group ~= nil then
		-- CalcSetup silently clamps an out-of-range mainSocketGroup (CalcSetup.lua:1068), so validate here.
		local gi = resolveIndex(args.group, labelsOf(before.groups), "skill group")
		if gi ~= build.mainSocketGroup then
			build.mainSocketGroup = gi
			markChanged()
		end
	end
	if args.skill ~= nil then
		local ms = mainSkillState()
		if not ms.skills or #ms.skills == 0 then error("the main skill group has no active skills", 0) end
		local si = resolveIndex(args.skill, labelsOf(ms.skills), "skill")
		build.skillsTab.socketGroupList[build.mainSocketGroup].mainActiveSkill = si
		markChanged()
	end
	if args.part ~= nil then
		-- PoE2 stat sets replace skill parts (no PoE2 skill has parts); keyed by grantedEffect.id (Build.lua:382-389).
		local effect = mainSrcInstance()
		local labels = {}
		for i, set in ipairs(effect.grantedEffect.statSets) do labels[i] = plain(set.label) end
		local pi = resolveIndex(args.part, labels, "stat set")
		local src = effect.srcInstance
		src.statSet = src.statSet or {}
		src.statSet[effect.grantedEffect.id] = pi
		markChanged()
	end
	if args.minionSkill ~= nil then
		local ms = mainSkillState()
		if not ms.minionSkills then error("the main skill has no minion skills", 0) end
		local mi = resolveIndex(args.minionSkill, labelsOf(ms.minionSkills), "minion skill")
		mainSrcInstance().srcInstance.skillMinionSkill = mi
		markChanged()
	end

	local after = mainSkillState()
	if after.group == before.group and after.skill == before.skill and after.part == before.part and after.minionSkill == before.minionSkill then
		return nil, false
	end
	local function pick(list, i) return list and list[i] and list[i].label end
	local text = pick(after.groups, after.group) or "?"
	local skill = pick(after.skills, after.skill)
	if skill and skill ~= text then text = text .. " › " .. skill end
	if after.parts and #after.parts > 1 then text = text .. " (" .. pick(after.parts, after.part) .. ")" end
	if after.minionSkills then text = text .. ", minion: " .. (pick(after.minionSkills, after.minionSkill) or "?") end
	return after, "Main skill: " .. text
end, { mutates = true })

---------------------------------------------------------------- level and name
ctx.register("setLevel", function(args)
	local auto = args.auto == true or args.auto == "true"
	if auto or (args.auto ~= nil and args.level == nil) then
		if auto == (build.characterLevelAutoMode and true or false) then return nil, false end
		-- Same as the levelScalingButton (Build.lua:202-208).
		build.characterLevelAutoMode = auto
		build.controls.levelScalingButton.label = auto and "Auto" or "Manual"
		build.configTab:BuildModList()
		markChanged()
		return { level = build.characterLevel, auto = auto },
			auto and ("Level: auto (now " .. build.characterLevel .. ")") or ("Level: manual at " .. build.characterLevel)
	end
	local n = tonumber(args.level)
	if not n or n % 1 ~= 0 or n < 1 or n > 100 then error("level must be a whole number from 1 to 100 (or pass auto=true)", 0) end
	if n == build.characterLevel and not build.characterLevelAutoMode then return nil, false end
	local old = build.characterLevel
	-- The level box's change handler (Build.lua:209-216): sets the level, switches auto mode off, rebuilds config mods.
	build.controls.characterLevel:SetText(tostring(n), true)
	return { level = n, auto = false }, old == n and ("Level: manual at " .. n) or ("Level " .. old .. " → " .. n)
end, { mutates = true })

ctx.register("setBuildName", function(args)
	if type(args.name) == "string" and #args.name > 1000 then error("name is too long (max 100 characters)", 0) end
	local name = type(args.name) == "string" and ctx.trim(args.name) or ""
	if name == "" then error("name must be a non-empty string", 0) end
	if #name > 100 then error("name is too long (max 100 characters)", 0) end
	if name == build.buildName then return nil, false end
	local old = build.buildName
	build.buildName = name
	return { buildName = name }, "Renamed build '" .. tostring(old) .. "' → '" .. name .. "'"
end, { mutates = true })
