function widget:GetInfo()
	return {
		name = "Build Suggestion List",
		desc = "Shows timestamped building suggestions and removes them when completed",
		author = "Codex + NapoleonBlownapart",
		version = "0.7.0",
		date = "2026-03-10",
		license = "GNU GPL, v2 or later",
		layer = 0,
		enabled = true,
	}
end

local spEcho = Spring.Echo
local spGetGameSeconds = Spring.GetGameSeconds
local spGetTeamResources = Spring.GetTeamResources
local spGetTeamStatsHistory = Spring.GetTeamStatsHistory
local spGetMyTeamID = Spring.GetMyTeamID
local spGetSpectatingState = Spring.GetSpectatingState
local spGetTeamInfo = Spring.GetTeamInfo
local spGetTeamList = Spring.GetTeamList
local spGetGaiaTeamID = Spring.GetGaiaTeamID
local spGetTeamRulesParam = Spring.GetTeamRulesParam
local spGetTeamUnits = Spring.GetTeamUnits
local spGetUnitDefID = Spring.GetUnitDefID
local spGetUnitHealth = Spring.GetUnitHealth
local spGetViewGeometry = Spring.GetViewGeometry
local spIsGUIHidden = Spring.IsGUIHidden

local glColor = gl.Color
local glRect = gl.Rect
local glText = gl.Text
local glTexture = gl.Texture
local glTexRect = gl.TexRect

local floor = math.floor
local max = math.max
local min = math.min
local lower = string.lower
local sub = string.sub
local gsub = string.gsub
local format = string.format
local concat = table.concat
local tsort = table.sort
local tremove = table.remove

local vsx, vsy = spGetViewGeometry()
local myTeamID = nil
local myFaction = nil
local isSpectator = false
local teamContextInitialized = false
local font = nil

local panelX = 35
local panelY = 0
local panelPositionLoadedFromConfig = false
local basePanelWidth = 360
local minPanelWidth = 320
local maxPanelWidthFraction = 0.68
local panelWidth = basePanelWidth
local panelPadding = 10
local basePanelTitleHeight = 26
local basePanelRowHeight = 48
local panelTitleHeight = basePanelTitleHeight
local panelRowHeight = basePanelRowHeight
local fontScale = 1
local minFontScale = 0.75
local maxFontScale = 2.0

local dragging = false
local dragOffsetX = 0
local dragOffsetY = 0

local unitLookup = nil
local suggestions = {}
local customSuggestionSpecsByProfile = {}
local overflowState = {
	metal = { candidateSince = nil },
	energy = { candidateSince = nil },
}
local dynamicAlerts = {
	metal = nil,
	energy = nil,
}
local dynamicDismissed = {
	metal = false,
	energy = false,
}
local reactiveRuleStateByKey = {}
local activeReactiveRules = {}
local storageUnitDefIDByResource = {
	metal = nil,
	energy = nil,
}
local removeButtonAreas = {}

local profileConfigDirectory = "LuaUI/Config/BAR_BuildSuggestionLists"
local defaultProfilePath = profileConfigDirectory .. "/default.json"
local loadedProfiles = {}
local availableProfileNames = { "none" }
local selectedProfileName = "none"
local waitingForFactionDetection = false

local dynamicCheckEveryFrames = 30
local overflowFillThreshold = 0.975
local overflowSentThreshold = 0.01
local overflowTriggerDelaySeconds = 3
local resourceTypes = { "metal", "energy" }

-- Reused frame buffers keep GC pressure low in DrawScreen.
local visibleNowEntries = {}
local visibleNowCount = 0
local removeButtonAreaCount = 0
local suggestionCells = {}
local suggestionCellCount = 0
local rowLayout = {
	inset = 4,
	iconPadding = 8,
	iconMaxSize = 34,
	textGap = 8,
	closeSize = 13,
	rightGap = 8,
	closeTextOffsetY = 1,
}

local factionBotLabs = {
	armada = "armlab",
	cortex = "corlab",
	legion = "leglab",
}

local factionNanoDefs = {
	armada = "armnanotc",
	cortex = "cornanotc",
	legion = "legnanotc",
}

local factionStorageDefs = {
	armada = {
		metal = "armmstor",
		energy = "armestor",
	},
	cortex = {
		metal = "cormstor",
		energy = "corestor",
	},
	legion = {
		metal = "legmstor",
		energy = "legestor",
	},
}

local actionHandlers = {}
local removeSuggestionEntry
local refreshSuggestionsForFaction

local function clamp(value, lo, hi)
	if value < lo then
		return lo
	end
	if value > hi then
		return hi
	end
	return value
end

local function refreshRowLayoutMetrics()
	rowLayout.inset = max(3, floor(4 * fontScale + 0.5))
	rowLayout.iconPadding = max(6, floor(8 * fontScale + 0.5))
	rowLayout.iconMaxSize = max(16, floor(34 * fontScale + 0.5))
	rowLayout.textGap = max(6, floor(8 * fontScale + 0.5))
	rowLayout.closeSize = max(10, floor(13 * fontScale + 0.5))
	rowLayout.rightGap = max(6, floor(8 * fontScale + 0.5))
	rowLayout.closeTextOffsetY = max(0, floor(1 * fontScale))
end

local function applyFontScale()
	fontScale = clamp(fontScale, minFontScale, maxFontScale)
	panelTitleHeight = floor(basePanelTitleHeight * fontScale + 0.5)
	panelRowHeight = floor(basePanelRowHeight * fontScale + 0.5)
	refreshRowLayoutMetrics()
end

local function trim(s)
	return (s and s:match("^%s*(.-)%s*$")) or ""
end

local function getTextWidth(text, size)
	local s = tostring(text or "")
	if s == "" then
		return 0
	end
	if font and font.GetTextWidth then
		return font:GetTextWidth(s) * size
	end
	return (#s) * size * 0.55
end

local function fitTextToWidth(text, size, maxWidth)
	local s = tostring(text or "")
	if s == "" then
		return ""
	end
	if maxWidth <= 2 then
		return ""
	end
	if getTextWidth(s, size) <= maxWidth then
		return s
	end

	local ellipsis = "..."
	local ellipsisWidth = getTextWidth(ellipsis, size)
	if ellipsisWidth >= maxWidth then
		return ""
	end

	local lo = 0
	local hi = #s
	while lo < hi do
		local mid = floor((lo + hi + 1) * 0.5)
		local candidate = sub(s, 1, mid) .. ellipsis
		if getTextWidth(candidate, size) <= maxWidth then
			lo = mid
		else
			hi = mid - 1
		end
	end
	return sub(s, 1, lo) .. ellipsis
end

local function formatClock(seconds)
	local minutes = floor(seconds / 60)
	local secs = seconds % 60
	return format("%02d:%02d", minutes, secs)
end

local function formatResourceAmount(v)
	v = max(0, v or 0)
	if v >= 1000000 then
		return format("%.1fm", v / 1000000)
	end
	if v >= 1000 then
		return format("%.1fk", v / 1000)
	end
	return format("%d", floor(v + 0.5))
end

local function normalizeProfileName(name)
	if not name then
		return "none"
	end
	local normalized = lower(trim(name))
	normalized = gsub(normalized, "%.lua$", "")
	normalized = gsub(normalized, "%.json$", "")
	if normalized == "" then
		return "none"
	end
	return normalized
end

local function decodeJSON(jsonText)
	if type(jsonText) ~= "string" or jsonText == "" then
		return nil, "empty json text"
	end
	if Json and Json.decode then
		local ok, data = pcall(Json.decode, jsonText)
		if ok and type(data) == "table" then
			return data
		end
		return nil, "Json.decode failed"
	end
	if Spring.Utilities and Spring.Utilities.json and Spring.Utilities.json.decode then
		local ok, data = pcall(Spring.Utilities.json.decode, jsonText)
		if ok and type(data) == "table" then
			return data
		end
		return nil, "Spring.Utilities.json.decode failed"
	end
	return nil, "no JSON decoder available"
end

local function getProfileDisplayList()
	local out = {}
	for i = 1, #availableProfileNames do
		out[#out + 1] = availableProfileNames[i]
	end
	return concat(out, ", ")
end

local function getCustomSpecsForProfile(profileName, createIfMissing)
	local normalized = normalizeProfileName(profileName)
	if normalized == "" or normalized == "none" then
		return nil
	end
	local specs = customSuggestionSpecsByProfile[normalized]
	if not specs and createIfMissing then
		specs = {}
		customSuggestionSpecsByProfile[normalized] = specs
	end
	return specs
end

local function getActiveCustomSpecs(createIfMissing)
	return getCustomSpecsForProfile(selectedProfileName, createIfMissing)
end

local function normalizeCustomSpec(spec)
	if type(spec) ~= "table" then
		return nil
	end
	if type(spec.unitDefName) ~= "string" or type(spec.time) ~= "number" or spec.time < 0 then
		return nil
	end
	local unitDef = UnitDefNames[lower(spec.unitDefName)]
	if not unitDef then
		return nil
	end
	return {
		time = floor(spec.time + 0.5),
		unitDefName = UnitDefs[unitDef.id].name,
	}
end

local function normalizeUnitKey(s)
	if not s then
		return ""
	end
	return lower(gsub(s, "[^%w]+", ""))
end

local function makeSuggestionEntry(unitDefID, time, source, extra)
	local def = UnitDefs[unitDefID]
	if not def then
		return nil
	end
	local entry = {
		time = time,
		unitDefID = unitDefID,
		unitDefName = def.name,
		displayName = def.translatedHumanName or def.humanName or def.name,
		source = source,
	}
	if extra then
		for k, v in pairs(extra) do
			entry[k] = v
		end
	end
	return entry
end

local function sortSuggestions()
	tsort(suggestions, function(a, b)
		if a.time ~= b.time then
			return a.time < b.time
		end
		if a.displayName ~= b.displayName then
			return a.displayName < b.displayName
		end
		return a.unitDefID < b.unitDefID
	end)
end

local function sortCustomSpecs(specs)
	if type(specs) ~= "table" then
		return
	end
	tsort(specs, function(a, b)
		if a.time ~= b.time then
			return a.time < b.time
		end
		return a.unitDefName < b.unitDefName
	end)
end

local function normalizeFaction(sideName)
	if not sideName then
		return nil
	end

	local side = lower(sideName)
	if side == "arm" or side == "armada" or side:find("arm", 1, true) == 1 then
		return "armada"
	end
	if side == "cor" or side == "core" or side == "cortex" or side:find("cor", 1, true) == 1 then
		return "cortex"
	end
	if side == "leg" or side == "legion" or side:find("leg", 1, true) == 1 then
		return "legion"
	end

	return nil
end

local function detectFactionFromCommander(teamID)
	local teamUnits = spGetTeamUnits(teamID) or {}
	for i = 1, #teamUnits do
		local unitDefID = spGetUnitDefID(teamUnits[i])
		local unitDef = unitDefID and UnitDefs[unitDefID] or nil
		if unitDef and unitDef.customParams and unitDef.customParams.iscommander then
			local name = unitDef.name or ""
			if sub(name, 1, 3) == "arm" then
				return "armada"
			elseif sub(name, 1, 3) == "cor" then
				return "cortex"
			elseif sub(name, 1, 3) == "leg" then
				return "legion"
			end
		end
	end
	return nil
end

local function detectFaction(teamID)
	local _, _, _, _, side = spGetTeamInfo(teamID, false)
	local faction = normalizeFaction(side)
	if faction then
		return faction
	end

	local startUnit = spGetTeamRulesParam and spGetTeamRulesParam(teamID, "startUnit")
	if type(startUnit) == "string" then
		local fromStartUnit = normalizeFaction(startUnit)
		if fromStartUnit then
			return fromStartUnit
		end
		local loweredStart = lower(startUnit)
		if sub(loweredStart, 1, 3) == "arm" then
			return "armada"
		elseif sub(loweredStart, 1, 3) == "cor" then
			return "cortex"
		elseif sub(loweredStart, 1, 3) == "leg" then
			return "legion"
		end
	end

	return detectFactionFromCommander(teamID)
end

local function isPlayableTeamID(teamID)
	if type(teamID) ~= "number" or teamID < 0 then
		return false
	end
	local gaiaTeamID = spGetGaiaTeamID and spGetGaiaTeamID() or nil
	if gaiaTeamID and teamID == gaiaTeamID then
		return false
	end
	local _, leaderID = spGetTeamInfo(teamID, false)
	return leaderID ~= nil
end

local function getTeamCandidateInfo(teamID)
	if not isPlayableTeamID(teamID) then
		return nil
	end
	local _, _, isDead = spGetTeamInfo(teamID, false)
	return {
		id = teamID,
		isDead = (isDead and true) or false,
		faction = detectFaction(teamID),
	}
end

local function resolveObservedTeamCandidate(previousTeamID)
	local myCurrentTeamID = spGetMyTeamID()
	local currentInfo = getTeamCandidateInfo(myCurrentTeamID)
	local previousInfo = getTeamCandidateInfo(previousTeamID)

	-- Fast path for spectator viewpoint switches: stay on currently viewed team when possible.
	if currentInfo and not currentInfo.isDead and currentInfo.faction then
		return currentInfo
	end
	if previousInfo and not previousInfo.isDead and previousInfo.faction then
		return previousInfo
	end
	if currentInfo and not currentInfo.isDead then
		return currentInfo
	end
	if previousInfo and not previousInfo.isDead then
		return previousInfo
	end
	if currentInfo then
		return currentInfo
	end
	if previousInfo then
		return previousInfo
	end

	-- Slow fallback only when no current/previous team candidate is usable.
	local teamList = spGetTeamList and spGetTeamList() or {}
	for i = 1, #teamList do
		local info = getTeamCandidateInfo(teamList[i])
		if info and not info.isDead and info.faction then
			return info
		end
	end
	for i = 1, #teamList do
		local info = getTeamCandidateInfo(teamList[i])
		if info and not info.isDead then
			return info
		end
	end
	for i = 1, #teamList do
		local info = getTeamCandidateInfo(teamList[i])
		if info then
			return info
		end
	end
	return nil
end

local function addUnitLookupKey(lookup, key, unitDefID)
	local normalized = normalizeUnitKey(key)
	if normalized == "" then
		return
	end

	local bucket = lookup[normalized]
	if not bucket then
		lookup[normalized] = { unitDefID }
		return
	end

	for i = 1, #bucket do
		if bucket[i] == unitDefID then
			return
		end
	end
	bucket[#bucket + 1] = unitDefID
end

local function buildUnitLookup()
	local lookup = {}
	for unitDefID, def in pairs(UnitDefs) do
		addUnitLookupKey(lookup, def.name, unitDefID)
		addUnitLookupKey(lookup, def.humanName, unitDefID)
		addUnitLookupKey(lookup, def.translatedHumanName, unitDefID)
	end
	unitLookup = lookup
end

local function preferredFactionPrefix()
	if myFaction == "armada" then
		return "arm"
	end
	if myFaction == "cortex" then
		return "cor"
	end
	if myFaction == "legion" then
		return "leg"
	end
	return nil
end

local function resolvePreferredUnitDefID(candidateIDs)
	if not candidateIDs or #candidateIDs == 0 then
		return nil
	end

	local preferredPrefix = preferredFactionPrefix()
	if preferredPrefix then
		for i = 1, #candidateIDs do
			local defName = UnitDefs[candidateIDs[i]].name or ""
			if sub(defName, 1, 3) == preferredPrefix then
				return candidateIDs[i]
			end
		end
	end

	return candidateIDs[1]
end

local function resolveUnitDefFromInput(unitText)
	if not unitText or unitText == "" then
		return nil, "missing unit"
	end

	local cleaned = trim(unitText)
	if cleaned == "" then
		return nil, "missing unit"
	end

	local lowered = lower(cleaned)
	local canonicalBotLab = factionBotLabs[myFaction]
	local botLabAlias = normalizeUnitKey(cleaned)
	if canonicalBotLab and (botLabAlias == "botlab" or botLabAlias == "t1botlab" or botLabAlias == "lab") then
		local def = UnitDefNames[canonicalBotLab]
		if def then
			return def.id
		end
	end

	if botLabAlias == "nano" or botLabAlias == "nanoturret" or botLabAlias == "constructionturret" then
		local preferredNano = factionNanoDefs[myFaction]
		if preferredNano and UnitDefNames[preferredNano] then
			return UnitDefNames[preferredNano].id
		end
		local nanoCandidates = {}
		local fallbackNanoNames = { "armnanotc", "cornanotc", "legnanotc" }
		for i = 1, #fallbackNanoNames do
			local def = UnitDefNames[fallbackNanoNames[i]]
			if def then
				nanoCandidates[#nanoCandidates + 1] = def.id
			end
		end
		local chosen = resolvePreferredUnitDefID(nanoCandidates)
		if chosen then
			return chosen
		end
	end

	if botLabAlias == "energystorage" or botLabAlias == "estorage" then
		local storageDefID = resolveStorageUnitDefID("energy")
		if storageDefID then
			return storageDefID
		end
	end
	if botLabAlias == "metalstorage" or botLabAlias == "mstorage" then
		local storageDefID = resolveStorageUnitDefID("metal")
		if storageDefID then
			return storageDefID
		end
	end

	local direct = UnitDefNames[lowered]
	if direct then
		return direct.id
	end

	local normalized = normalizeUnitKey(cleaned)
	if normalized == "" then
		return nil, "invalid unit key"
	end

	local candidates = unitLookup and unitLookup[normalized]
	if not candidates then
		return nil, "unit not found"
	end

	return resolvePreferredUnitDefID(candidates)
end

local function resourceLabel(resource)
	if resource == "metal" then
		return "Metal"
	end
	return "Energy"
end

local function getExcessFromStatsSnapshot(resource, snapshot)
	if not snapshot then
		return nil
	end
	if resource == "metal" then
		return snapshot.metalExcess
	end
	return snapshot.energyExcess
end

local function getLatestTeamStatsSnapshot(teamID)
	local range = spGetTeamStatsHistory(teamID)
	if not range or range <= 0 then
		return nil
	end
	local history = spGetTeamStatsHistory(teamID, range)
	if not history or #history <= 0 then
		return nil
	end
	return history[#history]
end

local function getResourceOverflowSnapshot(teamID, resource)
	local cur, storage, _, income, expense, _, sent = spGetTeamResources(teamID, resource)
	cur = cur or 0
	storage = storage or 0
	income = income or 0
	expense = expense or 0
	sent = sent or 0
	local fill = 0
	if storage > 0 then
		fill = cur / storage
	end
	local overflowing = fill >= overflowFillThreshold and (sent > overflowSentThreshold or (income - expense) > 0)
	return overflowing, {
		current = cur,
		storage = storage,
		fill = fill,
		income = income,
		expense = expense,
		sent = sent,
	}
end

local function resolveStorageUnitDefID(resource)
	local factionMap = factionStorageDefs[myFaction]
	if factionMap then
		local preferredName = factionMap[resource]
		if preferredName and UnitDefNames[preferredName] then
			return UnitDefNames[preferredName].id
		end
	end

	local prefix = preferredFactionPrefix()
	if prefix then
		local bestID = nil
		local bestScore = nil
		for unitDefID, def in pairs(UnitDefs) do
			if def.isBuilding and sub(def.name or "", 1, 3) == prefix then
				local storageAmount = (resource == "metal") and (def.metalStorage or 0) or (def.energyStorage or 0)
				if storageAmount > 0 then
					local techLevel = tonumber(def.customParams and def.customParams.techlevel) or 1
					local score = (techLevel * 100000) + (def.metalCost or 0)
					if not bestScore or score < bestScore then
						bestScore = score
						bestID = unitDefID
					end
				end
			end
		end
		if bestID then
			return bestID
		end
	end

	local fallbackNames
	if resource == "metal" then
		fallbackNames = { "armmstor", "cormstor", "legmstor" }
	else
		fallbackNames = { "armestor", "corestor", "legestor" }
	end
	for i = 1, #fallbackNames do
		local def = UnitDefNames[fallbackNames[i]]
		if def then
			return def.id
		end
	end

	for unitDefID, def in pairs(UnitDefs) do
		if def.isBuilding then
			local storageAmount = (resource == "metal") and (def.metalStorage or 0) or (def.energyStorage or 0)
			if storageAmount > 0 then
				return unitDefID
			end
		end
	end
	return nil
end

local function refreshStorageUnitCache()
	storageUnitDefIDByResource.metal = resolveStorageUnitDefID("metal")
	storageUnitDefIDByResource.energy = resolveStorageUnitDefID("energy")
end

local function parseTimestamp(raw)
	local text = trim(raw)
	if text == "" then
		return nil, "missing timestamp"
	end

	local hh, mm, ss = text:match("^(%d+):(%d+):(%d+)$")
	if hh then
		hh = tonumber(hh)
		mm = tonumber(mm)
		ss = tonumber(ss)
		if mm < 60 and ss < 60 then
			return (hh * 3600) + (mm * 60) + ss
		end
		return nil, "timestamp must be HH:MM:SS with MM/SS < 60"
	end

	local m, s = text:match("^(%d+):(%d+)$")
	if m then
		m = tonumber(m)
		s = tonumber(s)
		if s < 60 then
			return (m * 60) + s
		end
		return nil, "timestamp must be MM:SS with SS < 60"
	end

	local seconds = tonumber(text)
	if seconds and seconds >= 0 then
		return floor(seconds + 0.5)
	end

	return nil, "timestamp must be seconds or MM:SS"
end

local function parseProfileEntry(rawEntry)
	if type(rawEntry) ~= "table" then
		return nil, "entry is not a table"
	end

	local unitInput = rawEntry.unitDefName or rawEntry.unit or rawEntry.name
	if type(unitInput) ~= "string" or trim(unitInput) == "" then
		return nil, "missing unit/unitDefName"
	end

	local timeRaw = rawEntry.time
	if timeRaw == nil then
		timeRaw = rawEntry.timestamp
	end
	if timeRaw == nil then
		timeRaw = rawEntry.at
	end
	if timeRaw == nil then
		return nil, "missing time"
	end

	local timeSeconds
	if type(timeRaw) == "number" then
		timeSeconds = floor(max(0, timeRaw) + 0.5)
	elseif type(timeRaw) == "string" then
		local parsed, err = parseTimestamp(timeRaw)
		if not parsed then
			return nil, err
		end
		timeSeconds = parsed
	else
		return nil, "time must be number or string"
	end

	return {
		unitInput = trim(unitInput),
		time = timeSeconds,
	}
end

local function parseNumericField(source, keys)
	if type(source) ~= "table" then
		return nil
	end
	for i = 1, #keys do
		local n = tonumber(source[keys[i]])
		if n ~= nil then
			return n
		end
	end
	return nil
end

local function parsePositiveNumericField(source, keys)
	local n = parseNumericField(source, keys)
	if n and n > 0 then
		return n
	end
	return nil
end

local function normalizePercentThreshold(v)
	if v == nil then
		return nil
	end
	if v <= 1 then
		return v * 100
	end
	return v
end

local function parseOptionalText(value)
	if type(value) ~= "string" then
		return nil
	end
	local t = trim(value)
	if t == "" then
		return nil
	end
	return t
end

local function parseReactiveTriggerEntry(rawEntry)
	if type(rawEntry) ~= "table" then
		return nil, "trigger entry is not a table"
	end

	local unitInput = rawEntry.unitDefName or rawEntry.unit or rawEntry.name
	if type(unitInput) ~= "string" or trim(unitInput) == "" then
		return nil, "missing trigger unit/unitDefName"
	end

	local triggerSource = rawEntry.trigger
	if type(triggerSource) ~= "table" then
		triggerSource = rawEntry.when
	end
	if type(triggerSource) ~= "table" then
		triggerSource = rawEntry.conditions
	end
	if type(triggerSource) ~= "table" then
		triggerSource = rawEntry
	end

	local unitsPerStep = parseNumericField(triggerSource, { "unitsPerStep", "countPerStep", "suggestionsPerStep", "unitCountPerStep" })
	if unitsPerStep == nil then
		unitsPerStep = parseNumericField(rawEntry, { "unitsPerStep", "countPerStep", "suggestionsPerStep", "unitCountPerStep" })
	end
	unitsPerStep = floor(max(1, (unitsPerStep or 1)) + 0.5)

	local maxDesired = parseNumericField(triggerSource, { "maxDesired", "maxSuggestions", "maxCount" })
	if maxDesired == nil then
		maxDesired = parseNumericField(rawEntry, { "maxDesired", "maxSuggestions", "maxCount" })
	end
	if maxDesired ~= nil then
		maxDesired = floor(max(0, maxDesired) + 0.5)
	end

	local entry = {
		unitInput = trim(unitInput),
		delaySeconds = max(0, parseNumericField(rawEntry, { "delaySeconds", "triggerDelaySeconds", "delay" }) or overflowTriggerDelaySeconds),
		cause = parseOptionalText(rawEntry.cause or rawEntry.label or rawEntry.title),
		info = parseOptionalText(rawEntry.info or rawEntry.details),
		metalPercentGte = normalizePercentThreshold(parseNumericField(triggerSource, { "metalPercentGte", "metalPercentAtLeast", "metalPercentMin", "metalPercentAbove" })),
		metalPercentLte = normalizePercentThreshold(parseNumericField(triggerSource, { "metalPercentLte", "metalPercentAtMost", "metalPercentMax", "metalPercentBelow" })),
		energyPercentGte = normalizePercentThreshold(parseNumericField(triggerSource, { "energyPercentGte", "energyPercentAtLeast", "energyPercentMin", "energyPercentAbove" })),
		energyPercentLte = normalizePercentThreshold(parseNumericField(triggerSource, { "energyPercentLte", "energyPercentAtMost", "energyPercentMax", "energyPercentBelow" })),
		metalIncomeGte = parseNumericField(triggerSource, { "metalIncomeGte", "metalIncomeAtLeast", "metalIncomeMin", "metalIncomeAbove" }),
		metalIncomeLte = parseNumericField(triggerSource, { "metalIncomeLte", "metalIncomeAtMost", "metalIncomeMax", "metalIncomeBelow" }),
		energyIncomeGte = parseNumericField(triggerSource, { "energyIncomeGte", "energyIncomeAtLeast", "energyIncomeMin", "energyIncomeAbove" }),
		energyIncomeLte = parseNumericField(triggerSource, { "energyIncomeLte", "energyIncomeAtMost", "energyIncomeMax", "energyIncomeBelow" }),
		metalIncomeStep = parsePositiveNumericField(triggerSource, { "metalIncomeStep", "metalIncomePerUnit", "metalIncomeEvery", "metalStep" }) or parsePositiveNumericField(rawEntry, { "metalIncomeStep", "metalIncomePerUnit", "metalIncomeEvery", "metalStep" }),
		energyIncomeStep = parsePositiveNumericField(triggerSource, { "energyIncomeStep", "energyIncomePerUnit", "energyIncomeEvery", "energyStep" }) or parsePositiveNumericField(rawEntry, { "energyIncomeStep", "energyIncomePerUnit", "energyIncomeEvery", "energyStep" }),
		unitsPerStep = unitsPerStep,
		maxDesired = maxDesired,
	}

	local hasCondition =
		(entry.metalPercentGte ~= nil) or
		(entry.metalPercentLte ~= nil) or
		(entry.energyPercentGte ~= nil) or
		(entry.energyPercentLte ~= nil) or
		(entry.metalIncomeGte ~= nil) or
		(entry.metalIncomeLte ~= nil) or
		(entry.energyIncomeGte ~= nil) or
		(entry.energyIncomeLte ~= nil) or
		(entry.metalIncomeStep ~= nil) or
		(entry.energyIncomeStep ~= nil)
	if not hasCondition then
		return nil, "trigger has no supported condition"
	end

	return entry
end

local function makeDefaultProfileContent()
	local template = {
		"{",
		"  \"_comments\": [",
		"    \"Build Suggestion profile (JSON).\",",
		"    \"UnitDef names list: https://github.com/beyond-all-reason/Beyond-All-Reason/blob/master/language/en/units.json\",",
		"    \"Time supports: seconds, MM:SS, HH:MM:SS\",",
		"    \"Reactive trigger supports threshold keys and recurring step keys (energyIncomeStep / metalIncomeStep).\",",
		"    \"Complete example is under _example; copy from there and then delete _example.\"",
		"  ],",
		"  \"_example\": {",
		"    \"armada\": {",
		"      \"build\": [",
		"        { \"unitDefName\": \"armlab\", \"time\": \"00:00\" },",
		"        { \"unitDefName\": \"armmex\", \"time\": \"01:20\" }",
		"      ],",
		"      \"reactiveTriggers\": [",
		"        { \"unitDefName\": \"nano\", \"trigger\": { \"energyIncomeStep\": 200 }, \"cause\": \"Energy income supports another Construction Turret\", \"delaySeconds\": 2 },",
		"        { \"unitDefName\": \"energy storage\", \"trigger\": { \"metalIncomeStep\": 500 }, \"cause\": \"Metal income needs more Energy Storage\", \"delaySeconds\": 2 },",
		"        { \"unitDefName\": \"energy storage\", \"trigger\": { \"energyPercentGte\": 90 }, \"cause\": \"Energy storage near full (>= 90%)\", \"delaySeconds\": 2 },",
		"        { \"unitDefName\": \"metal storage\", \"trigger\": { \"metalPercentGte\": 75 }, \"cause\": \"Metal storage near full (>= 75%)\", \"delaySeconds\": 2 }",
		"      ]",
		"    }",
		"  },",
		"  \"name\": \"default\",",
		"  \"armada\": {",
		"    \"build\": [",
		"      { \"unitDefName\": \"armlab\", \"time\": \"00:00\" }",
		"    ],",
		"    \"reactiveTriggers\": [",
		"      { \"unitDefName\": \"nano\", \"trigger\": { \"energyIncomeStep\": 200 }, \"cause\": \"Energy income supports another Construction Turret\", \"delaySeconds\": 2 },",
		"      { \"unitDefName\": \"energy storage\", \"trigger\": { \"metalIncomeStep\": 500 }, \"cause\": \"Metal income needs more Energy Storage\", \"delaySeconds\": 2 },",
		"      { \"unitDefName\": \"energy storage\", \"trigger\": { \"energyPercentGte\": 90 }, \"cause\": \"Energy storage near full (>= 90%)\", \"delaySeconds\": 2 },",
		"      { \"unitDefName\": \"metal storage\", \"trigger\": { \"metalPercentGte\": 75 }, \"cause\": \"Metal storage near full (>= 75%)\", \"delaySeconds\": 2 }",
		"    ]",
		"  },",
		"  \"cortex\": {",
		"    \"build\": [",
		"      { \"unitDefName\": \"corlab\", \"time\": \"00:00\" }",
		"    ],",
		"    \"reactiveTriggers\": [",
		"      { \"unitDefName\": \"nano\", \"trigger\": { \"energyIncomeStep\": 200 }, \"cause\": \"Energy income supports another Construction Turret\", \"delaySeconds\": 2 },",
		"      { \"unitDefName\": \"energy storage\", \"trigger\": { \"metalIncomeStep\": 500 }, \"cause\": \"Metal income needs more Energy Storage\", \"delaySeconds\": 2 },",
		"      { \"unitDefName\": \"energy storage\", \"trigger\": { \"energyPercentGte\": 90 }, \"cause\": \"Energy storage near full (>= 90%)\", \"delaySeconds\": 2 },",
		"      { \"unitDefName\": \"metal storage\", \"trigger\": { \"metalPercentGte\": 75 }, \"cause\": \"Metal storage near full (>= 75%)\", \"delaySeconds\": 2 }",
		"    ]",
		"  },",
		"  \"legion\": {",
		"    \"build\": [",
		"      { \"unitDefName\": \"leglab\", \"time\": \"00:00\" }",
		"    ],",
		"    \"reactiveTriggers\": [",
		"      { \"unitDefName\": \"nano\", \"trigger\": { \"energyIncomeStep\": 200 }, \"cause\": \"Energy income supports another Construction Turret\", \"delaySeconds\": 2 },",
		"      { \"unitDefName\": \"energy storage\", \"trigger\": { \"metalIncomeStep\": 500 }, \"cause\": \"Metal income needs more Energy Storage\", \"delaySeconds\": 2 },",
		"      { \"unitDefName\": \"energy storage\", \"trigger\": { \"energyPercentGte\": 90 }, \"cause\": \"Energy storage near full (>= 90%)\", \"delaySeconds\": 2 },",
		"      { \"unitDefName\": \"metal storage\", \"trigger\": { \"metalPercentGte\": 75 }, \"cause\": \"Metal storage near full (>= 75%)\", \"delaySeconds\": 2 }",
		"    ]",
		"  }",
		"}",
	}
	return concat(template, "\n") .. "\n"
end

local function ensureDefaultProfileFile()
	Spring.CreateDir(profileConfigDirectory)
	local f = io.open(defaultProfilePath, "r")
	if f then
		f:close()
		return
	end

	local out, err = io.open(defaultProfilePath, "w")
	if not out then
		spEcho("[Build Suggestion List] Failed to create default profile:", err or "")
		return
	end
	out:write(makeDefaultProfileContent())
	out:close()
end

local function refreshAvailableProfileNames()
	availableProfileNames = { "none" }
	for profileName in pairs(loadedProfiles) do
		availableProfileNames[#availableProfileNames + 1] = profileName
	end
	tsort(availableProfileNames, function(a, b)
		if a == "none" then
			return true
		end
		if b == "none" then
			return false
		end
		return a < b
	end)
end

local function includeLuaProfileTable(path)
	local modes = { VFS.RAW_FIRST, VFS.RAW, nil }
	for i = 1, #modes do
		local mode = modes[i]
		local ok, data
		if mode == nil then
			ok, data = pcall(VFS.Include, path)
		else
			ok, data = pcall(VFS.Include, path, nil, mode)
		end
		if ok and type(data) == "table" then
			return data
		end
	end
	return nil
end

local function includeJSONProfileTable(path)
	local modes = { VFS.RAW_FIRST, VFS.RAW, nil }
	local decodeError = nil
	for i = 1, #modes do
		local mode = modes[i]
		local text
		if mode == nil then
			text = VFS.LoadFile(path)
		else
			text = VFS.LoadFile(path, mode)
		end
		if type(text) == "string" and text ~= "" then
			local data, err = decodeJSON(text)
			if type(data) == "table" then
				return data
			end
			decodeError = err or "unknown decode error"
		end
	end
	return nil, decodeError
end

local function listProfileFiles()
	local jsonFiles = {}
	local luaFiles = {}
	local seenJSON = {}
	local seenLua = {}
	local modes = { VFS.RAW_FIRST, VFS.RAW, nil }
	for i = 1, #modes do
		local mode = modes[i]
		local jsonList
		local luaList
		if mode == nil then
			jsonList = VFS.DirList(profileConfigDirectory, "*.json")
			luaList = VFS.DirList(profileConfigDirectory, "*.lua")
		else
			jsonList = VFS.DirList(profileConfigDirectory, "*.json", mode)
			luaList = VFS.DirList(profileConfigDirectory, "*.lua", mode)
		end
		if jsonList then
			for j = 1, #jsonList do
				local path = jsonList[j]
				if not seenJSON[path] then
					seenJSON[path] = true
					jsonFiles[#jsonFiles + 1] = path
				end
			end
		end
		if luaList then
			for j = 1, #luaList do
				local path = luaList[j]
				if not seenLua[path] then
					seenLua[path] = true
					luaFiles[#luaFiles + 1] = path
				end
			end
		end
	end
	tsort(jsonFiles)
	tsort(luaFiles)
	local files = {}
	for i = 1, #luaFiles do
		files[#files + 1] = luaFiles[i]
	end
	for i = 1, #jsonFiles do
		files[#files + 1] = jsonFiles[i]
	end
	return files
end

local function loadProfileFile(path)
	local pathLower = lower(path)
	local data
	local loadErr = nil
	if sub(pathLower, -5) == ".json" then
		data, loadErr = includeJSONProfileTable(path)
	else
		data = includeLuaProfileTable(path)
	end
	if type(data) ~= "table" then
		spEcho("[Build Suggestion List] Failed to load profile:", tostring(path), loadErr or "")
		return
	end

	local fileName = path:match("([^/\\]+)%.[^/\\]+$") or path
	local profileName = normalizeProfileName(fileName)
	if profileName == "" then
		return
	end
	if profileName == "none" then
		spEcho("[Build Suggestion List] Skipping profile file named 'none' (reserved).")
		return
	end

	local source = data.factions
	if type(source) ~= "table" then
		source = data
	end

	local byFaction = {
		armada = {},
		cortex = {},
		legion = {},
	}
	local reactiveByFaction = {
		armada = {},
		cortex = {},
		legion = {},
	}
	local anyEntries = false
	local anyReactive = false
	local factionOrder = { "armada", "cortex", "legion" }
	for i = 1, #factionOrder do
		local faction = factionOrder[i]
		local section = source[faction]
		local buildList = nil
		local reactiveList = nil
		if type(section) == "table" then
			if #section > 0 then
				buildList = section
			else
				buildList = section.build or section.buildSuggestions or section.suggestions or section.plan
				reactiveList = section.reactiveTriggers or section.reactive or section.triggers
			end
		end
		if not reactiveList and type(source.reactiveTriggers) == "table" and type(source.reactiveTriggers[faction]) == "table" then
			reactiveList = source.reactiveTriggers[faction]
		end

		if type(buildList) == "table" then
			for j = 1, #buildList do
				local entry, err = parseProfileEntry(buildList[j])
				if entry then
					byFaction[faction][#byFaction[faction] + 1] = entry
					anyEntries = true
				else
					spEcho(format("[Build Suggestion List] Skipping invalid %s entry in profile '%s' (%s): %s", faction, profileName, tostring(path), tostring(err)))
				end
			end
		end

		if type(reactiveList) == "table" then
			for j = 1, #reactiveList do
				local triggerEntry, err = parseReactiveTriggerEntry(reactiveList[j])
				if triggerEntry then
					reactiveByFaction[faction][#reactiveByFaction[faction] + 1] = triggerEntry
					anyReactive = true
				else
					spEcho(format("[Build Suggestion List] Skipping invalid %s reactive trigger in profile '%s' (%s): %s", faction, profileName, tostring(path), tostring(err)))
				end
			end
		end
	end

	if not anyEntries and not anyReactive then
		spEcho(format("[Build Suggestion List] Profile '%s' has no valid build or reactive entries, skipping.", profileName))
		return
	end

	loadedProfiles[profileName] = {
		name = profileName,
		path = path,
		factions = byFaction,
		reactive = reactiveByFaction,
	}
end

local function loadBuildListProfiles()
	ensureDefaultProfileFile()
	loadedProfiles = {}

	local fileList = listProfileFiles()
	for i = 1, #fileList do
		loadProfileFile(fileList[i])
	end

	refreshAvailableProfileNames()
	if selectedProfileName ~= "none" and not loadedProfiles[selectedProfileName] then
		spEcho("[Build Suggestion List] Selected profile missing, switching to 'none'.")
		selectedProfileName = "none"
	end
end

local function getSelectedProfileEntriesForFaction(faction)
	if selectedProfileName == "none" then
		return {}
	end
	local profile = loadedProfiles[selectedProfileName]
	if not profile then
		return {}
	end
	return profile.factions[faction] or {}
end

local function getSelectedReactiveEntriesForFaction(faction)
	if selectedProfileName == "none" then
		return {}
	end
	local profile = loadedProfiles[selectedProfileName]
	if not profile or type(profile.reactive) ~= "table" then
		return {}
	end
	return profile.reactive[faction] or {}
end

local function addSuggestionEntry(unitDefID, time, source, extra)
	local entry = makeSuggestionEntry(unitDefID, time, source, extra)
	if not entry then
		return nil
	end
	suggestions[#suggestions + 1] = entry
	sortSuggestions()
	return entry
end

local function rebuildSuggestionsFromPlans()
	suggestions = {}

	local profileEntries = getSelectedProfileEntriesForFaction(myFaction)
	for i = 1, #profileEntries do
		local spec = profileEntries[i]
		local unitDefID, err = resolveUnitDefFromInput(spec.unitInput)
		if unitDefID then
			addSuggestionEntry(unitDefID, spec.time, "profile", {
				profileName = selectedProfileName,
			})
		else
			spEcho(format("[Build Suggestion List] Profile '%s': could not resolve unit '%s' (%s)", selectedProfileName, tostring(spec.unitInput), tostring(err)))
		end
	end

	if selectedProfileName == "none" then
		return
	end

	local customSuggestionSpecs = getActiveCustomSpecs(false) or {}
	for i = 1, #customSuggestionSpecs do
		local spec = customSuggestionSpecs[i]
		local unitDef = UnitDefNames[spec.unitDefName]
		if unitDef then
			addSuggestionEntry(unitDef.id, spec.time, "custom", {
				customProfileName = selectedProfileName,
			})
		end
	end
end

local function rebuildActiveReactiveRules()
	activeReactiveRules = {}
	reactiveRuleStateByKey = {}
	if not myFaction then
		return
	end

	local reactiveSpecs = getSelectedReactiveEntriesForFaction(myFaction)
	for i = 1, #reactiveSpecs do
		local spec = reactiveSpecs[i]
		local unitDefID, err = resolveUnitDefFromInput(spec.unitInput)
		if unitDefID then
			local key = selectedProfileName .. "|" .. myFaction .. "|" .. i
			local rule = {
				key = key,
				unitDefID = unitDefID,
				delaySeconds = spec.delaySeconds or overflowTriggerDelaySeconds,
				recurringIncome = (spec.metalIncomeStep ~= nil) or (spec.energyIncomeStep ~= nil),
				metalIncomeStep = spec.metalIncomeStep,
				energyIncomeStep = spec.energyIncomeStep,
				unitsPerStep = spec.unitsPerStep or 1,
				maxDesired = spec.maxDesired,
				cause = spec.cause,
				info = spec.info,
				metalPercentGte = spec.metalPercentGte,
				metalPercentLte = spec.metalPercentLte,
				energyPercentGte = spec.energyPercentGte,
				energyPercentLte = spec.energyPercentLte,
				metalIncomeGte = spec.metalIncomeGte,
				metalIncomeLte = spec.metalIncomeLte,
				energyIncomeGte = spec.energyIncomeGte,
				energyIncomeLte = spec.energyIncomeLte,
			}
			activeReactiveRules[#activeReactiveRules + 1] = rule
			reactiveRuleStateByKey[key] = {
				candidateSince = nil,
				dismissed = false,
				alert = nil,
				entries = {},
			}
		else
			spEcho(format("[Build Suggestion List] Profile '%s': could not resolve reactive trigger unit '%s' (%s)", selectedProfileName, tostring(spec.unitInput), tostring(err)))
		end
	end
end

local function evaluateReactiveRule(rule, resourceSnapshots)
	local metal = resourceSnapshots.metal or {}
	local energy = resourceSnapshots.energy or {}
	local metalPercent = (metal.fill or 0) * 100
	local energyPercent = (energy.fill or 0) * 100
	local metalIncome = metal.income or 0
	local energyIncome = energy.income or 0

	if rule.metalPercentGte and metalPercent < rule.metalPercentGte then
		return false
	end
	if rule.metalPercentLte and metalPercent > rule.metalPercentLte then
		return false
	end
	if rule.energyPercentGte and energyPercent < rule.energyPercentGte then
		return false
	end
	if rule.energyPercentLte and energyPercent > rule.energyPercentLte then
		return false
	end
	if rule.metalIncomeGte and metalIncome < rule.metalIncomeGte then
		return false
	end
	if rule.metalIncomeLte and metalIncome > rule.metalIncomeLte then
		return false
	end
	if rule.energyIncomeGte and energyIncome < rule.energyIncomeGte then
		return false
	end
	if rule.energyIncomeLte and energyIncome > rule.energyIncomeLte then
		return false
	end
	return true
end

local function calculateRecurringRuleDesiredCount(rule, resourceSnapshots)
	local metal = resourceSnapshots.metal or {}
	local energy = resourceSnapshots.energy or {}
	local metalIncome = metal.income or 0
	local energyIncome = energy.income or 0
	local steps = 0

	if rule.metalIncomeStep and rule.metalIncomeStep > 0 then
		steps = steps + floor(max(0, metalIncome) / rule.metalIncomeStep)
	end
	if rule.energyIncomeStep and rule.energyIncomeStep > 0 then
		steps = steps + floor(max(0, energyIncome) / rule.energyIncomeStep)
	end

	local desired = steps * max(1, floor((rule.unitsPerStep or 1) + 0.5))
	if rule.maxDesired and rule.maxDesired >= 0 then
		desired = min(desired, floor(rule.maxDesired + 0.5))
	end
	if desired < 0 then
		desired = 0
	end
	return desired, metalIncome, energyIncome
end

local function buildFinishedUnitCountMapForRecurringRules()
	local watchByDefID = {}
	local watchCount = 0
	for i = 1, #activeReactiveRules do
		local rule = activeReactiveRules[i]
		if rule.recurringIncome and rule.unitDefID then
			if not watchByDefID[rule.unitDefID] then
				watchByDefID[rule.unitDefID] = true
				watchCount = watchCount + 1
			end
		end
	end
	if watchCount == 0 or not myTeamID then
		return {}
	end

	local counts = {}
	local teamUnits = spGetTeamUnits(myTeamID) or {}
	for i = 1, #teamUnits do
		local unitID = teamUnits[i]
		local _, _, _, _, buildProgress = spGetUnitHealth(unitID)
		if buildProgress and buildProgress >= 1 then
			local unitDefID = spGetUnitDefID(unitID)
			if unitDefID and watchByDefID[unitDefID] then
				counts[unitDefID] = (counts[unitDefID] or 0) + 1
			end
		end
	end
	return counts
end

local function buildReactiveRuleTexts(rule, resourceSnapshots)
	local metal = resourceSnapshots.metal or {}
	local energy = resourceSnapshots.energy or {}
	local metalPercent = floor(((metal.fill or 0) * 100) + 0.5)
	local energyPercent = floor(((energy.fill or 0) * 100) + 0.5)
	local metalIncome = metal.income or 0
	local energyIncome = energy.income or 0

	local cause = rule.cause
	if not cause then
		local parts = {}
		if rule.metalPercentGte or rule.metalPercentLte then
			parts[#parts + 1] = "M " .. metalPercent .. "%"
		end
		if rule.energyPercentGte or rule.energyPercentLte then
			parts[#parts + 1] = "E " .. energyPercent .. "%"
		end
		if rule.metalIncomeGte or rule.metalIncomeLte then
			parts[#parts + 1] = "M income " .. format("%.1f", metalIncome)
		end
		if rule.energyIncomeGte or rule.energyIncomeLte then
			parts[#parts + 1] = "E income " .. format("%.1f", energyIncome)
		end
		cause = (#parts > 0) and concat(parts, " | ") or "Reactive trigger"
	end

	local info = rule.info
	if not info then
		info = format("Now M:%d%% (%.1f/s) E:%d%% (%.1f/s)", metalPercent, metalIncome, energyPercent, energyIncome)
	end
	return cause, info
end

local function buildRecurringRuleTexts(rule, resourceSnapshots, desiredCount, builtCount, pendingCount)
	local metal = resourceSnapshots.metal or {}
	local energy = resourceSnapshots.energy or {}
	local metalIncome = metal.income or 0
	local energyIncome = energy.income or 0
	local cause = rule.cause

	if not cause then
		local parts = {}
		if rule.energyIncomeStep then
			parts[#parts + 1] = format("E income %.1f/s (1 per %.0f)", energyIncome, rule.energyIncomeStep)
		end
		if rule.metalIncomeStep then
			parts[#parts + 1] = format("M income %.1f/s (1 per %.0f)", metalIncome, rule.metalIncomeStep)
		end
		cause = (#parts > 0) and concat(parts, " | ") or "Recurring trigger"
	end

	local info = rule.info
	if not info then
		local parts = {}
		if rule.energyIncomeStep then
			parts[#parts + 1] = format("E %.1f/s", energyIncome)
		end
		if rule.metalIncomeStep then
			parts[#parts + 1] = format("M %.1f/s", metalIncome)
		end
		parts[#parts + 1] = format("Target:%d", desiredCount)
		parts[#parts + 1] = format("Built:%d", builtCount)
		if pendingCount and pendingCount > 0 then
			parts[#parts + 1] = format("Pending:%d", pendingCount)
		end
		info = concat(parts, " | ")
	end
	return cause, info
end

local function activateReactiveRuleAlert(rule, state, now, resourceSnapshots)
	local cause, info = buildReactiveRuleTexts(rule, resourceSnapshots)
	local entry = addSuggestionEntry(rule.unitDefID, now, "dynamic", {
		dynamic = true,
		dynamicTriggerKey = rule.key,
		dynamicInfo = info,
		dynamicCause = cause,
	})
	if not entry then
		return
	end

	state.alert = { entry = entry }
	spEcho("[Build Suggestion List] Dynamic alert: " .. cause)
end

local function updateReactiveRuleAlerts(now, resourceSnapshots)
	if #activeReactiveRules == 0 then
		return
	end

	local finishedCounts = buildFinishedUnitCountMapForRecurringRules()
	for i = 1, #activeReactiveRules do
		local rule = activeReactiveRules[i]
		local state = reactiveRuleStateByKey[rule.key]
		if not state then
			state = { candidateSince = nil, dismissed = false, alert = nil, entries = {} }
			reactiveRuleStateByKey[rule.key] = state
		end

		if rule.recurringIncome then
			local conditionActive = evaluateReactiveRule(rule, resourceSnapshots)
			local desiredCount = 0
			if conditionActive then
				desiredCount = select(1, calculateRecurringRuleDesiredCount(rule, resourceSnapshots))
			end

			local builtCount = finishedCounts[rule.unitDefID] or 0
			local targetMissing = desiredCount - builtCount
			if targetMissing < 0 then
				targetMissing = 0
			end

			local entries = {}
			if type(state.entries) == "table" then
				for j = 1, #state.entries do
					local entry = state.entries[j]
					if entry then
						entries[#entries + 1] = entry
					end
				end
			end
			state.entries = entries

			local activeCount = #state.entries
			if targetMissing <= 0 then
				state.candidateSince = nil
				state.dismissed = false
				if activeCount > 0 then
					local def = UnitDefs[rule.unitDefID]
					local clearLabel = rule.cause or (def and (def.translatedHumanName or def.humanName or def.name)) or "recurring trigger"
					for j = activeCount, 1, -1 do
						removeSuggestionEntry(state.entries[j], "resolved")
					end
					state.entries = {}
					spEcho("[Build Suggestion List] Dynamic alert cleared: " .. clearLabel)
				end
			else
				if activeCount > targetMissing then
					for j = activeCount, targetMissing + 1, -1 do
						removeSuggestionEntry(state.entries[j], "resolved")
					end
					activeCount = targetMissing
				end

				if state.dismissed then
					state.candidateSince = nil
				else
					if activeCount < targetMissing then
						if not state.candidateSince then
							state.candidateSince = now
						end
						if (now - state.candidateSince) >= (rule.delaySeconds or overflowTriggerDelaySeconds) then
							local cause, info = buildRecurringRuleTexts(rule, resourceSnapshots, desiredCount, builtCount, targetMissing)
							for j = activeCount + 1, targetMissing do
								local entry = addSuggestionEntry(rule.unitDefID, now, "dynamic", {
									dynamic = true,
									dynamicTriggerKey = rule.key,
									dynamicInfo = info,
									dynamicCause = cause,
								})
								if entry then
									state.entries[#state.entries + 1] = entry
								end
							end
							state.candidateSince = now
							if #state.entries > 0 then
								spEcho("[Build Suggestion List] Dynamic alert: " .. cause)
							end
						end
					else
						state.candidateSince = nil
					end
				end
			end

			if #state.entries > 0 then
				local pendingCount = #state.entries
				local cause, info = buildRecurringRuleTexts(rule, resourceSnapshots, desiredCount, builtCount, pendingCount)
				for j = 1, #state.entries do
					local entry = state.entries[j]
					if entry then
						entry.dynamicCause = cause
						entry.dynamicInfo = info
					end
				end
			end
		else
			local active = evaluateReactiveRule(rule, resourceSnapshots)
			if active then
				if state.dismissed then
					state.candidateSince = nil
				else
					if not state.candidateSince then
						state.candidateSince = now
					end
					if not state.alert and (now - state.candidateSince) >= (rule.delaySeconds or overflowTriggerDelaySeconds) then
						activateReactiveRuleAlert(rule, state, now, resourceSnapshots)
						state.candidateSince = now
					end
				end
			else
				state.candidateSince = nil
				state.dismissed = false
				if state.alert and state.alert.entry then
					local def = UnitDefs[rule.unitDefID]
					local clearLabel = rule.cause or (def and (def.translatedHumanName or def.humanName or def.name)) or "reactive trigger"
					removeSuggestionEntry(state.alert.entry, "resolved")
					spEcho("[Build Suggestion List] Dynamic alert cleared: " .. clearLabel)
					state.alert = nil
				end
			end

			if state.alert and state.alert.entry then
				local cause, info = buildReactiveRuleTexts(rule, resourceSnapshots)
				state.alert.entry.dynamicCause = cause
				state.alert.entry.dynamicInfo = info
			end
		end
	end
end

local function consumeFinishedUnitsAtLoad()
	local finishedCounts = {}
	local teamUnits = spGetTeamUnits(myTeamID) or {}
	for i = 1, #teamUnits do
		local unitID = teamUnits[i]
		local _, _, _, _, buildProgress = spGetUnitHealth(unitID)
		if buildProgress and buildProgress >= 1 then
			local unitDefID = spGetUnitDefID(unitID)
			if unitDefID then
				finishedCounts[unitDefID] = (finishedCounts[unitDefID] or 0) + 1
			end
		end
	end

	if not next(finishedCounts) then
		return
	end

	local filtered = {}
	for i = 1, #suggestions do
		local entry = suggestions[i]
		local remaining = finishedCounts[entry.unitDefID] or 0
		if remaining > 0 then
			finishedCounts[entry.unitDefID] = remaining - 1
		else
			filtered[#filtered + 1] = entry
		end
	end
	suggestions = filtered
end

local function clearDynamicState()
	overflowState.metal.candidateSince = nil
	overflowState.energy.candidateSince = nil
	dynamicAlerts.metal = nil
	dynamicAlerts.energy = nil
	dynamicDismissed.metal = false
	dynamicDismissed.energy = false
	reactiveRuleStateByKey = {}
	activeReactiveRules = {}
end

local function updateDynamicEntryText(alert, overflowSnapshot, excessValue)
	local entry = alert.entry
	if not entry then
		return
	end

	if excessValue ~= nil then
		if alert.baselineExcess == nil then
			alert.baselineExcess = excessValue
		end
		local wasted = excessValue - alert.baselineExcess
		if wasted < 0 then
			wasted = 0
		end
		alert.wastedSinceStart = wasted
	end

	local resource = alert.resource
	local resourceShort = (resource == "metal") and "M" or "E"
	local wastedAmount = formatResourceAmount(alert.wastedSinceStart or 0)
	entry.dynamicInfo = "Wasted since alert: " .. wastedAmount .. " " .. resourceShort

	local fillPercent = overflowSnapshot and overflowSnapshot.fill and floor(overflowSnapshot.fill * 100 + 0.5) or nil
	if fillPercent then
		entry.dynamicCause = resourceLabel(resource) .. " overflow (" .. fillPercent .. "% full)"
	else
		entry.dynamicCause = resourceLabel(resource) .. " overflow"
	end
end

local function activateDynamicOverflowAlert(resource, now, overflowSnapshot, initialExcess)
	if dynamicAlerts[resource] then
		return
	end

	local storageUnitDefID = storageUnitDefIDByResource[resource]
	if not storageUnitDefID then
		return
	end

	local entry = addSuggestionEntry(storageUnitDefID, now, "dynamic", {
		dynamic = true,
		dynamicResource = resource,
		dynamicInfo = "",
		dynamicCause = "",
	})
	if not entry then
		return
	end

	local alert = {
		resource = resource,
		entry = entry,
		baselineExcess = initialExcess,
		wastedSinceStart = 0,
	}
	dynamicAlerts[resource] = alert
	updateDynamicEntryText(alert, overflowSnapshot, initialExcess)
	spEcho("[Build Suggestion List] Dynamic alert: " .. resourceLabel(resource) .. " overflow detected.")
end

local function updateDynamicAlerts(now)
	if not myTeamID then
		return
	end

	local statsSnapshot = getLatestTeamStatsSnapshot(myTeamID)
	local resourceSnapshots = {}
	for i = 1, #resourceTypes do
		local resource = resourceTypes[i]
		local overflowing, overflowSnapshot = getResourceOverflowSnapshot(myTeamID, resource)
		resourceSnapshots[resource] = overflowSnapshot
		local excessValue = getExcessFromStatsSnapshot(resource, statsSnapshot)
		local candidate = overflowState[resource]
		local alert = dynamicAlerts[resource]

		if overflowing then
			if dynamicDismissed[resource] then
				candidate.candidateSince = nil
			else
				if not candidate.candidateSince then
					candidate.candidateSince = now
				end
				if not alert and (now - candidate.candidateSince) >= overflowTriggerDelaySeconds then
					activateDynamicOverflowAlert(resource, now, overflowSnapshot, excessValue)
					alert = dynamicAlerts[resource]
					candidate.candidateSince = now
				end
			end
		else
			candidate.candidateSince = nil
			dynamicDismissed[resource] = false
			if alert then
				removeSuggestionEntry(alert.entry, "resolved")
				spEcho("[Build Suggestion List] Dynamic alert cleared: " .. resourceLabel(resource) .. " overflow resolved.")
				alert = nil
			end
		end

		if alert then
			updateDynamicEntryText(alert, overflowSnapshot, excessValue)
		end
	end
	updateReactiveRuleAlerts(now, resourceSnapshots)
end

local function refreshFont()
	if WG and WG["fonts"] and WG["fonts"].getFont then
		font = WG["fonts"].getFont(nil, 1, 0.2, 1.3)
	else
		font = nil
	end
end

local function visibleSuggestionCount(now)
	local count = 0
	for i = 1, #suggestions do
		if suggestions[i].time <= now then
			count = count + 1
		end
	end
	return count
end

local function collectVisibleSuggestions(now)
	local count = 0
	for i = 1, #suggestions do
		local entry = suggestions[i]
		if entry.time <= now then
			count = count + 1
			visibleNowEntries[count] = entry
		end
	end
	for i = count + 1, visibleNowCount do
		visibleNowEntries[i] = nil
	end
	visibleNowCount = count
	return count
end

local function nextUpcomingSuggestion(now)
	for i = 1, #suggestions do
		if suggestions[i].time > now then
			return suggestions[i]
		end
	end
	return nil
end

local function buildDynamicMetaLine(entry)
	local cause = entry.dynamicCause or "Reactive suggestion"
	local info = entry.dynamicInfo or ""
	if info ~= "" then
		return cause .. " | " .. info
	end
	return cause
end

local function getDesiredPanelWidth(visibleCount, now)
	local bodySize = 14 * fontScale
	local metaSize = 11 * fontScale
	local helperSize = 13 * fontScale
	local timeSize = 13 * fontScale
	local titleSize = 16 * fontScale
	local dynamicTagSize = 11 * fontScale
	local dynamicMetaSize = 10 * fontScale
	local gap = 8 * fontScale
	local maxTextWidth = 0

	if visibleCount > 0 then
		for i = 1, visibleCount do
			local item = visibleNowEntries[i]
			if item.dynamic then
				local nameLineWidth = getTextWidth(item.displayName, bodySize) + gap + getTextWidth("DYNAMIC", dynamicTagSize)
				local metaLineWidth = getTextWidth(buildDynamicMetaLine(item), dynamicMetaSize)
				maxTextWidth = max(maxTextWidth, nameLineWidth, metaLineWidth)
			else
				local rightText = formatClock(item.time)
				local nameLineWidth = getTextWidth(item.displayName, bodySize) + gap + getTextWidth(rightText, timeSize)
				maxTextWidth = max(maxTextWidth, nameLineWidth, getTextWidth("Suggested now", metaSize))
			end
		end
	else
		if waitingForFactionDetection or not myFaction then
			if myTeamID then
				maxTextWidth = max(maxTextWidth, getTextWidth("Waiting for faction detection", helperSize))
			else
				maxTextWidth = max(maxTextWidth, getTextWidth("Waiting for team detection", helperSize))
			end
			maxTextWidth = max(maxTextWidth, getTextWidth("Profiles: " .. getProfileDisplayList(), 11 * fontScale))
		elseif #suggestions == 0 then
			maxTextWidth = max(maxTextWidth, getTextWidth("All listed builds completed", helperSize))
		else
			local nextEntry = nextUpcomingSuggestion(now)
			maxTextWidth = max(maxTextWidth, getTextWidth("No suggestions due yet", helperSize))
			if nextEntry then
				maxTextWidth = max(maxTextWidth, getTextWidth("Next: " .. nextEntry.displayName .. " @ " .. formatClock(nextEntry.time), 12 * fontScale))
			end
		end
	end

	local titleWidth = getTextWidth("Build Suggestions", titleSize) + (panelPadding * 2) + 20
	local rowWidth = (panelPadding * 2) + rowLayout.iconPadding + rowLayout.iconMaxSize + rowLayout.textGap + maxTextWidth + rowLayout.rightGap + rowLayout.closeSize + (rowLayout.inset * 2)
	local desired = max(basePanelWidth, floor(max(titleWidth, rowWidth) + 0.5))
	local maxPanelWidth = max(basePanelWidth, floor(vsx * maxPanelWidthFraction + 0.5))
	return clamp(desired, minPanelWidth, maxPanelWidth)
end

local function getPanelHeight(visibleCount)
	local rows = (visibleCount > 0) and visibleCount or 1
	return (panelPadding * 2) + panelTitleHeight + (rows * panelRowHeight)
end

local function clampPanelPositionForCount(visibleCount)
	local panelHeight = getPanelHeight(visibleCount)
	panelX = clamp(panelX, 0, max(0, vsx - panelWidth))
	panelY = clamp(panelY, 0, max(0, vsy - panelHeight))
end

local function isInsidePanel(x, y)
	local visibleCount = visibleSuggestionCount(spGetGameSeconds())
	local panelHeight = getPanelHeight(visibleCount)
	return x >= panelX and x <= panelX + panelWidth and y >= panelY and y <= panelY + panelHeight
end

-- Cell object holding row geometry + model data for a single visible suggestion row.
local SuggestionCell = {}
SuggestionCell.__index = SuggestionCell

function SuggestionCell:new()
	return setmetatable({
		entry = nil,
		rowTop = 0,
		rowLeft = 0,
		rowRight = 0,
		rowBottom = 0,
		rowInnerTop = 0,
		rowMidY = 0,
		rowMetaY = 0,
		iconLeft = 0,
		iconBottom = 0,
		iconRight = 0,
		iconTop = 0,
		textLeft = 0,
		closeLeft = 0,
		closeBottom = 0,
		closeRight = 0,
		closeTop = 0,
		rightTextX = 0,
	}, SuggestionCell)
end

function SuggestionCell:layout(entry, rowTop)
	self.entry = entry
	self.rowTop = rowTop
	self.rowLeft = panelX + panelPadding
	self.rowRight = panelX + panelWidth - panelPadding
	self.rowBottom = rowTop - panelRowHeight + 6
	self.rowInnerTop = rowTop - 2
	self.rowMidY = self.rowInnerTop - (20 * fontScale)
	self.rowMetaY = self.rowInnerTop - (34 * fontScale)

	self.iconLeft = self.rowLeft + rowLayout.iconPadding
	self.iconBottom = self.rowBottom + rowLayout.inset
	self.iconTop = self.rowInnerTop - rowLayout.inset
	local iconSize = max(16, min(self.iconTop - self.iconBottom, rowLayout.iconMaxSize))
	self.iconRight = self.iconLeft + iconSize
	self.textLeft = self.iconRight + rowLayout.textGap

	self.closeRight = self.rowRight - rowLayout.inset
	self.closeTop = self.rowInnerTop - rowLayout.inset
	self.closeLeft = self.closeRight - rowLayout.closeSize
	self.closeBottom = self.closeTop - rowLayout.closeSize
	self.rightTextX = self.closeLeft - rowLayout.rightGap
end

local function getSuggestionCell(index)
	local cell = suggestionCells[index]
	if not cell then
		cell = SuggestionCell:new()
		suggestionCells[index] = cell
	end
	return cell
end

local function layoutVisibleSuggestionCells(panelHeight, visibleCount)
	for i = 1, visibleCount do
		local rowTop = panelY + panelHeight - panelPadding - panelTitleHeight - ((i - 1) * panelRowHeight)
		getSuggestionCell(i):layout(visibleNowEntries[i], rowTop)
	end
	suggestionCellCount = visibleCount
end

local function clearRemoveButtonAreas()
	removeButtonAreaCount = 0
end

local function addRemoveButtonArea(cell)
	removeButtonAreaCount = removeButtonAreaCount + 1
	local area = removeButtonAreas[removeButtonAreaCount]
	if not area then
		area = {}
		removeButtonAreas[removeButtonAreaCount] = area
	end
	area.left = cell.closeLeft
	area.bottom = cell.closeBottom
	area.right = cell.closeRight
	area.top = cell.closeTop
	area.entry = cell.entry
end

local function drawIcon(unitDefID, left, bottom, right, top)
	glColor(1, 1, 1, 1)
	glTexture("#" .. unitDefID)
	glTexRect(left, bottom, right, top)
	glTexture(false)
end

local function drawRectOutline(left, bottom, right, top, thickness, r, g, b, a)
	glColor(r, g, b, a)
	glRect(left, top - thickness, right, top)
	glRect(left, bottom, right, bottom + thickness)
	glRect(left, bottom, left + thickness, top)
	glRect(right - thickness, bottom, right, top)
end

local function drawRemoveButton(cell)
	glColor(0.22, 0.07, 0.07, 0.9)
	glRect(cell.closeLeft, cell.closeBottom, cell.closeRight, cell.closeTop)
	drawRectOutline(cell.closeLeft, cell.closeBottom, cell.closeRight, cell.closeTop, 1, 1, 0.25, 0.25, 0.95)
	glColor(1, 0.35, 0.35, 1)
	local textSize = max(9, rowLayout.closeSize * 0.9)
	local centerX = (cell.closeLeft + cell.closeRight) * 0.5
	local centerY = (cell.closeBottom + cell.closeTop) * 0.5
	-- gl.Text anchors on baseline; shift down slightly for visual center.
	local baselineY = centerY - (textSize * 0.34)
	glText("x", centerX, baselineY, textSize, "oc")
end

local function isPointInRect(x, y, left, bottom, right, top)
	return x >= left and x <= right and y >= bottom and y <= top
end

local function removeCustomSpecForEntry(entry)
	if entry.source ~= "custom" then
		return
	end
	local profileName = normalizeProfileName(entry.customProfileName or selectedProfileName)
	local customSuggestionSpecs = getCustomSpecsForProfile(profileName, false)
	if not customSuggestionSpecs then
		return
	end
	for i = 1, #customSuggestionSpecs do
		local spec = customSuggestionSpecs[i]
		if spec.time == entry.time and spec.unitDefName == entry.unitDefName then
			tremove(customSuggestionSpecs, i)
			return
		end
	end
end

removeSuggestionEntry = function(entry, reason)
	if not entry then
		return nil
	end
	for i = 1, #suggestions do
		if suggestions[i] == entry then
			local removed = entry
			tremove(suggestions, i)
			if removed.source == "custom" and reason == "manual" then
				removeCustomSpecForEntry(removed)
			end
			if removed.dynamicResource then
				local resource = removed.dynamicResource
				if dynamicAlerts[resource] and dynamicAlerts[resource].entry == removed then
					dynamicAlerts[resource] = nil
				end
				if reason == "manual" then
					dynamicDismissed[resource] = true
				elseif reason == "resolved" then
					dynamicDismissed[resource] = false
				end
				overflowState[resource].candidateSince = nil
				if reason == "built" then
					overflowState[resource].candidateSince = spGetGameSeconds()
				end
			end
			if removed.dynamicTriggerKey then
				local state = reactiveRuleStateByKey[removed.dynamicTriggerKey]
				if state then
					if state.alert and state.alert.entry == removed then
						state.alert = nil
					end
					if type(state.entries) == "table" and #state.entries > 0 then
						for idx = #state.entries, 1, -1 do
							if state.entries[idx] == removed then
								tremove(state.entries, idx)
								break
							end
						end
					end
					if reason == "manual" then
						state.dismissed = true
					elseif reason == "resolved" then
						state.dismissed = false
					end
					state.candidateSince = nil
					if reason == "built" then
						state.candidateSince = spGetGameSeconds()
					end
				end
			end
			return removed
		end
	end
	return nil
end

local function removeOneSuggestionForUnitDef(unitDefID, reason)
	local fallbackEntry = nil
	for i = 1, #suggestions do
		local entry = suggestions[i]
		if entry.unitDefID == unitDefID then
			if entry.dynamic then
				return removeSuggestionEntry(entry, reason or "built")
			end
			if not fallbackEntry then
				fallbackEntry = entry
			end
		end
	end
	if fallbackEntry then
		return removeSuggestionEntry(fallbackEntry, reason or "built")
	end
	return nil
end

local function echoHelp()
	spEcho("[Build Suggestion List] Commands:")
	spEcho("  /luaui buildsuggest add <unit> <MM:SS|seconds>")
	spEcho("  /luaui buildsuggest fontsize <scale>    (0.75 - 2.00)")
	spEcho("  /luaui buildsuggest profiles")
	spEcho("  /luaui buildsuggest profile <name|none>")
	spEcho("  /luaui buildsuggest list")
	spEcho("  /luaui buildsuggest clearcustom   (active profile; all if profile=none)")
	spEcho("  /luaui buildsuggest reset")
	spEcho("  Profile files are JSON in " .. profileConfigDirectory .. " (see default.json for reactive trigger examples).")
	spEcho("  Dynamic storage alerts are added automatically on sustained overflow.")
end

local function echoSuggestionList()
	local now = spGetGameSeconds()
	if #suggestions == 0 then
		spEcho("[Build Suggestion List] No pending suggestions.")
		return
	end
	spEcho("[Build Suggestion List] Pending suggestions:")
	for i = 1, #suggestions do
		local entry = suggestions[i]
		if entry.dynamic then
			spEcho(format("  %d) %s [dynamic] %s | %s", i, entry.displayName, entry.dynamicCause or "", entry.dynamicInfo or ""))
		else
			local state = (entry.time <= now) and "visible" or ("at " .. formatClock(entry.time))
			local sourceLabel = entry.source or "plan"
			if entry.source == "custom" and entry.customProfileName then
				sourceLabel = "custom:" .. tostring(entry.customProfileName)
			end
			spEcho(format("  %d) %s (%s) [%s] [%s]", i, entry.displayName, formatClock(entry.time), state, sourceLabel))
		end
	end
end

local function addCustomSuggestion(unitText, timestampText)
	if selectedProfileName == "none" then
		spEcho("[Build Suggestion List] 'none' profile is reactive-only. Select a profile first: /luaui buildsuggest profile <name>")
		return false
	end

	local timeSeconds, timeErr = parseTimestamp(timestampText)
	if not timeSeconds then
		spEcho("[Build Suggestion List] Invalid timestamp: " .. timeErr)
		return false
	end

	local unitDefID, unitErr = resolveUnitDefFromInput(unitText)
	if not unitDefID then
		spEcho("[Build Suggestion List] Invalid unit '" .. tostring(unitText) .. "': " .. tostring(unitErr))
		return false
	end

	if not addSuggestionEntry(unitDefID, timeSeconds, "custom", {
		customProfileName = selectedProfileName,
	}) then
		spEcho("[Build Suggestion List] Failed to add suggestion entry.")
		return false
	end

	local customSuggestionSpecs = getActiveCustomSpecs(true)
	local canonicalName = UnitDefs[unitDefID].name
	customSuggestionSpecs[#customSuggestionSpecs + 1] = {
		time = timeSeconds,
		unitDefName = canonicalName,
	}
	sortCustomSpecs(customSuggestionSpecs)

	spEcho(format("[Build Suggestion List] Added to profile '%s': %s at %s", selectedProfileName, UnitDefs[unitDefID].translatedHumanName or UnitDefs[unitDefID].humanName or canonicalName, formatClock(timeSeconds)))
	return true
end

local function clearCustomSuggestions()
	if selectedProfileName == "none" then
		customSuggestionSpecsByProfile = {}
		spEcho("[Build Suggestion List] Cleared all custom suggestions.")
	else
		customSuggestionSpecsByProfile[selectedProfileName] = {}
		spEcho("[Build Suggestion List] Cleared custom suggestions for profile '" .. selectedProfileName .. "'.")
	end
	if myFaction then
		refreshSuggestionsForFaction()
	end
	local visibleCount = visibleSuggestionCount(spGetGameSeconds())
	clampPanelPositionForCount(visibleCount)
end

local function resetToDefaults()
	customSuggestionSpecsByProfile = {}
	if myFaction then
		refreshSuggestionsForFaction()
	end
	local visibleCount = visibleSuggestionCount(spGetGameSeconds())
	clampPanelPositionForCount(visibleCount)
	spEcho("[Build Suggestion List] Reset custom suggestions for all profiles.")
end

local function listProfiles()
	loadBuildListProfiles()
	spEcho("[Build Suggestion List] Available profiles: " .. getProfileDisplayList())
	if #availableProfileNames <= 1 then
		spEcho("[Build Suggestion List] No profile files found in " .. profileConfigDirectory)
	end
	if selectedProfileName == "none" then
		spEcho("[Build Suggestion List] Active profile: none (reactive suggestions only)")
	else
		spEcho("[Build Suggestion List] Active profile: " .. selectedProfileName)
	end
end

local function selectProfile(profileName)
	loadBuildListProfiles()
	local normalized = normalizeProfileName(profileName)
	if normalized == "" then
		normalized = "none"
	end
	if normalized ~= "none" and not loadedProfiles[normalized] then
		spEcho("[Build Suggestion List] Unknown profile '" .. tostring(profileName) .. "'.")
		spEcho("[Build Suggestion List] Available profiles: " .. getProfileDisplayList())
		return false
	end

	selectedProfileName = normalized
	if myTeamID then
		if myFaction then
			refreshSuggestionsForFaction()
		end
		clampPanelPositionForCount(visibleSuggestionCount(spGetGameSeconds()))
	end

	if normalized == "none" then
		spEcho("[Build Suggestion List] Active profile set to 'none' (reactive suggestions only).")
	else
		spEcho("[Build Suggestion List] Active profile set to '" .. normalized .. "'.")
	end
	return true
end

local function setFontScaleValue(value)
	local n = tonumber(value)
	if not n then
		spEcho("[Build Suggestion List] Usage: /luaui buildsuggest fontsize <scale>")
		return false
	end

	fontScale = clamp(n, minFontScale, maxFontScale)
	applyFontScale()
	clampPanelPositionForCount(visibleSuggestionCount(spGetGameSeconds()))
	spEcho(format("[Build Suggestion List] Font scale set to %.2f", fontScale))
	return true
end

local function tokenizeWords(command)
	local words = {}
	for w in command:gmatch("%S+") do
		words[#words + 1] = w
	end
	return words
end

local function handleBuildSuggestCommand(command)
	local trimmed = trim(command)
	if trimmed == "" then
		return false
	end

	local words = tokenizeWords(trimmed)
	local head = lower(words[1] or "")
	if head ~= "buildsuggest" then
		return false
	end

	local subCommand = lower(words[2] or "help")
	if subCommand == "help" then
		echoHelp()
		return true
	end
	if subCommand == "list" then
		echoSuggestionList()
		return true
	end
	if subCommand == "clearcustom" then
		clearCustomSuggestions()
		return true
	end
	if subCommand == "reset" then
		resetToDefaults()
		return true
	end
	if subCommand == "fontsize" then
		setFontScaleValue(words[3])
		return true
	end
	if subCommand == "profiles" then
		listProfiles()
		return true
	end
	if subCommand == "profile" then
		if not words[3] then
			spEcho("[Build Suggestion List] Usage: /luaui buildsuggest profile <name|none>")
			return true
		end
		selectProfile(words[3])
		return true
	end
	if subCommand == "add" then
		if #words < 4 then
			spEcho("[Build Suggestion List] Usage: /luaui buildsuggest add <unit> <MM:SS|seconds>")
			return true
		end
		local timeToken = words[#words]
		local unitText = concat(words, " ", 3, #words - 1)
		addCustomSuggestion(unitText, timeToken)
		return true
	end

	spEcho("[Build Suggestion List] Unknown subcommand: " .. tostring(subCommand))
	echoHelp()
	return true
end

local function registerActionHandlers()
	actionHandlers.buildsuggest = function(_, args)
		local cmd = "buildsuggest"
		if args and args ~= "" then
			cmd = cmd .. " " .. args
		end
		handleBuildSuggestCommand(cmd)
	end

	widgetHandler:AddAction("buildsuggest", actionHandlers.buildsuggest, nil, "tp")
end

local function unregisterActionHandlers()
	widgetHandler:RemoveAction("buildsuggest")
	actionHandlers = {}
end

refreshSuggestionsForFaction = function()
	clearDynamicState()
	refreshStorageUnitCache()
	rebuildSuggestionsFromPlans()
	rebuildActiveReactiveRules()
	consumeFinishedUnitsAtLoad()
end

local function tryResolveFactionAndRefresh()
	if not myTeamID then
		return false
	end
	if myFaction then
		return true
	end

	local detectedFaction = detectFaction(myTeamID)
	if not detectedFaction then
		waitingForFactionDetection = true
		return false
	end

	myFaction = detectedFaction
	waitingForFactionDetection = false
	refreshSuggestionsForFaction()
	teamContextInitialized = true
	clampPanelPositionForCount(visibleSuggestionCount(spGetGameSeconds()))
	spEcho("[Build Suggestion List] Faction detected: " .. myFaction)
	return true
end

local function initializeForCurrentTeam()
	local wasTeamID = myTeamID
	local wasFaction = myFaction
	isSpectator = select(1, spGetSpectatingState()) and true or false

	local teamCandidate
	if isSpectator then
		teamCandidate = resolveObservedTeamCandidate(wasTeamID)
	else
		teamCandidate = getTeamCandidateInfo(spGetMyTeamID())
	end

	if not teamCandidate then
		myTeamID = nil
		myFaction = nil
		teamContextInitialized = false
		waitingForFactionDetection = true
		clearDynamicState()
		suggestions = {}
		return true
	end

	myTeamID = teamCandidate.id
	myFaction = teamCandidate.faction
	if myFaction then
		waitingForFactionDetection = false
		if myTeamID ~= wasTeamID or myFaction ~= wasFaction or not teamContextInitialized then
			refreshSuggestionsForFaction()
			teamContextInitialized = true
		end
	else
		teamContextInitialized = false
		waitingForFactionDetection = true
		clearDynamicState()
		suggestions = {}
	end
	return true
end

function widget:SetConfigData(data)
	if type(data) ~= "table" then
		return
	end

	if type(data.fontScale) == "number" then
		fontScale = clamp(data.fontScale, minFontScale, maxFontScale)
	end
	applyFontScale()

	if type(data.panelX) == "number" and type(data.panelY) == "number" then
		panelX = floor(data.panelX + 0.5)
		panelY = floor(data.panelY + 0.5)
		panelPositionLoadedFromConfig = true
	end

	customSuggestionSpecsByProfile = {}
	local loadedByProfile = false
	if type(data.customSuggestionSpecsByProfile) == "table" then
		for rawProfileName, specList in pairs(data.customSuggestionSpecsByProfile) do
			if type(rawProfileName) == "string" and type(specList) == "table" then
				local profileName = normalizeProfileName(rawProfileName)
				if profileName ~= "" and profileName ~= "none" then
					local normalizedSpecs = {}
					for i = 1, #specList do
						local normalizedSpec = normalizeCustomSpec(specList[i])
						if normalizedSpec then
							normalizedSpecs[#normalizedSpecs + 1] = normalizedSpec
						end
					end
					if #normalizedSpecs > 0 then
						sortCustomSpecs(normalizedSpecs)
						customSuggestionSpecsByProfile[profileName] = normalizedSpecs
						loadedByProfile = true
					end
				end
			end
		end
	end

	-- Migrate legacy flat list into the default profile bucket.
	if (not loadedByProfile) and type(data.customSuggestionSpecs) == "table" then
		local legacySpecs = {}
		for i = 1, #data.customSuggestionSpecs do
			local normalizedSpec = normalizeCustomSpec(data.customSuggestionSpecs[i])
			if normalizedSpec then
				legacySpecs[#legacySpecs + 1] = normalizedSpec
			end
		end
		if #legacySpecs > 0 then
			sortCustomSpecs(legacySpecs)
			customSuggestionSpecsByProfile.default = legacySpecs
		end
	end
end

function widget:GetConfigData()
	return {
		fontScale = fontScale,
		panelX = panelX,
		panelY = panelY,
		customSuggestionSpecsByProfile = customSuggestionSpecsByProfile,
		customSuggestionSpecs = customSuggestionSpecsByProfile.default or {},
	}
end

function widget:Initialize()
	buildUnitLookup()
	loadBuildListProfiles()
	applyFontScale()
	refreshFont()

	if not panelPositionLoadedFromConfig then
		panelY = vsy - 220
	end

	initializeForCurrentTeam()

	registerActionHandlers()
	clampPanelPositionForCount(visibleSuggestionCount(spGetGameSeconds()))
	spEcho("[Build Suggestion List] Configure with: /luaui buildsuggest add <unit> <MM:SS|seconds>")
	spEcho("[Build Suggestion List] Font scale: /luaui buildsuggest fontsize <scale>")
	spEcho("[Build Suggestion List] Profiles: " .. getProfileDisplayList())
	if #availableProfileNames <= 1 then
		spEcho("[Build Suggestion List] No profile files found in " .. profileConfigDirectory)
	end
	if selectedProfileName == "none" then
		spEcho("[Build Suggestion List] Active profile: none (reactive suggestions only)")
	else
		spEcho("[Build Suggestion List] Active profile: " .. selectedProfileName)
	end
	if isSpectator then
		if myTeamID then
			spEcho("[Build Suggestion List] Spectator mode: observing team " .. tostring(myTeamID) .. ".")
		else
			spEcho("[Build Suggestion List] Spectator mode: no playable non-Gaia team detected yet.")
		end
	end
	if waitingForFactionDetection then
		if myTeamID then
			spEcho("[Build Suggestion List] Waiting for faction detection. Suggestions will appear once faction data is available.")
		else
			spEcho("[Build Suggestion List] Waiting for team detection. Suggestions will appear once a team can be observed.")
		end
	end
	spEcho("[Build Suggestion List] Choose profile: /luaui buildsuggest profile <name|none>")
end

function widget:Shutdown()
	unregisterActionHandlers()
end

function widget:TextCommand(command)
	handleBuildSuggestCommand(command)
end

function widget:PlayerChanged()
	local oldTeamID = myTeamID
	local oldFaction = myFaction
	local oldSpectator = isSpectator
	initializeForCurrentTeam()
	if myTeamID ~= oldTeamID or myFaction ~= oldFaction or isSpectator ~= oldSpectator then
		clampPanelPositionForCount(visibleSuggestionCount(spGetGameSeconds()))
		if isSpectator and myTeamID then
			spEcho("[Build Suggestion List] Spectator mode: observing team " .. tostring(myTeamID) .. ".")
		end
		if myFaction and myTeamID then
			updateDynamicAlerts(spGetGameSeconds())
		end
	elseif not myFaction then
		tryResolveFactionAndRefresh()
	end
end

function widget:ViewResize(viewSizeX, viewSizeY)
	vsx = viewSizeX
	vsy = viewSizeY
	refreshFont()
	clampPanelPositionForCount(visibleSuggestionCount(spGetGameSeconds()))
end

function widget:GameFrame(n)
	if n % dynamicCheckEveryFrames ~= 0 then
		return
	end
	if select(1, spGetSpectatingState()) then
		local viewedTeamID = spGetMyTeamID()
		local needsContextRefresh = (not myTeamID) or (not myFaction) or (type(viewedTeamID) == "number" and viewedTeamID >= 0 and viewedTeamID ~= myTeamID)
		if needsContextRefresh then
			local oldTeamID = myTeamID
			local oldFaction = myFaction
			initializeForCurrentTeam()
			if myTeamID ~= oldTeamID or myFaction ~= oldFaction then
				clampPanelPositionForCount(visibleSuggestionCount(spGetGameSeconds()))
				if myTeamID then
					spEcho("[Build Suggestion List] Spectator mode: observing team " .. tostring(myTeamID) .. ".")
				end
			end
		end
	elseif not myTeamID then
		initializeForCurrentTeam()
		if not myTeamID then
			return
		end
	end
	if not myTeamID then
		return
	end
	if not myFaction then
		tryResolveFactionAndRefresh()
		return
	end
	updateDynamicAlerts(spGetGameSeconds())
end

function widget:UnitFinished(_, unitDefID, unitTeam)
	if unitTeam ~= myTeamID then
		return
	end
	removeOneSuggestionForUnitDef(unitDefID, "built")
	clampPanelPositionForCount(visibleSuggestionCount(spGetGameSeconds()))
end

function widget:UnitGiven(unitID, unitDefID, unitTeam)
	if unitTeam ~= myTeamID then
		return
	end
	local _, _, _, _, buildProgress = spGetUnitHealth(unitID)
	if buildProgress and buildProgress >= 1 then
		removeOneSuggestionForUnitDef(unitDefID, "built")
		clampPanelPositionForCount(visibleSuggestionCount(spGetGameSeconds()))
	end
end

function widget:MousePress(x, y, button)
	if button ~= 1 then
		return false
	end

	for i = 1, removeButtonAreaCount do
		local area = removeButtonAreas[i]
		if isPointInRect(x, y, area.left, area.bottom, area.right, area.top) then
			if removeSuggestionEntry(area.entry, "manual") then
				clampPanelPositionForCount(visibleSuggestionCount(spGetGameSeconds()))
			end
			return true
		end
	end

	if not isInsidePanel(x, y) then
		return false
	end
	dragging = true
	dragOffsetX = x - panelX
	dragOffsetY = y - panelY
	return true
end

function widget:MouseMove(x, y)
	if not dragging then
		return
	end
	panelX = x - dragOffsetX
	panelY = y - dragOffsetY
	clampPanelPositionForCount(visibleSuggestionCount(spGetGameSeconds()))
end

function widget:MouseRelease()
	dragging = false
end

local function drawPanelText(panelHeight, visibleCount, now)
	local titleSize = 16 * fontScale
	local bodySize = 14 * fontScale
	local metaSize = 11 * fontScale
	local helperSize = 13 * fontScale
	local tagSize = 11 * fontScale
	local dynamicMetaSize = 10 * fontScale
	local lineGap = 8 * fontScale
	local titleY = panelY + panelHeight - panelPadding - (16 * fontScale)

	if font then
		font:Begin()
		font:SetTextColor(1, 1, 1, 1)
		font:SetOutlineColor(0, 0, 0, 0.9)
		font:Print("Build Suggestions", panelX + panelPadding, titleY, titleSize, "o")

		if visibleCount == 0 then
			if waitingForFactionDetection or not myFaction then
				font:SetTextColor(0.9, 0.9, 0.75, 1)
				if myTeamID then
					font:Print("Waiting for faction detection", panelX + panelPadding + 10, panelY + panelPadding + 27, helperSize, "o")
				else
					font:Print("Waiting for team detection", panelX + panelPadding + 10, panelY + panelPadding + 27, helperSize, "o")
				end
				font:SetTextColor(0.75, 0.85, 0.95, 1)
				font:Print("Profiles: " .. getProfileDisplayList(), panelX + panelPadding + 10, panelY + panelPadding + 10, 11 * fontScale, "o")
			elseif #suggestions == 0 then
				font:SetTextColor(0.78, 0.94, 0.78, 1)
				font:Print("All listed builds completed", panelX + panelPadding + 10, panelY + panelPadding + 14, helperSize, "o")
			else
				local nextEntry = nextUpcomingSuggestion(now)
				font:SetTextColor(0.85, 0.85, 0.85, 1)
				font:Print("No suggestions due yet", panelX + panelPadding + 10, panelY + panelPadding + 27, helperSize, "o")
				if nextEntry then
					font:SetTextColor(0.78, 0.88, 1, 1)
					font:Print("Next: " .. nextEntry.displayName .. " @ " .. formatClock(nextEntry.time), panelX + panelPadding + 10, panelY + panelPadding + 10, 12 * fontScale, "o")
				end
			end
		else
			for i = 1, visibleCount do
				local cell = suggestionCells[i]
				local item = cell.entry
				local rowTextRight = cell.closeLeft - rowLayout.rightGap
				if item.dynamic then
					local dynamicTag = "DYNAMIC"
					local dynamicTagWidth = getTextWidth(dynamicTag, tagSize)
					local nameMaxWidth = max(30, (rowTextRight - dynamicTagWidth - lineGap) - cell.textLeft)
					local nameText = fitTextToWidth(item.displayName, bodySize, nameMaxWidth)
					local metaText = fitTextToWidth(buildDynamicMetaLine(item), dynamicMetaSize, max(30, rowTextRight - cell.textLeft))
					font:SetTextColor(1, 0.9, 0.9, 1)
					font:Print(nameText, cell.textLeft, cell.rowMidY, bodySize, "o")
					font:SetTextColor(1, 0.35, 0.35, 1)
					font:Print(dynamicTag, cell.rightTextX, cell.rowMidY, tagSize, "or")
					font:SetTextColor(1, 0.75, 0.75, 1)
					font:Print(metaText, cell.textLeft, cell.rowMetaY, dynamicMetaSize, "o")
				else
					local rightText = formatClock(item.time)
					local rightTextWidth = getTextWidth(rightText, 13 * fontScale)
					local nameMaxWidth = max(30, (rowTextRight - rightTextWidth - lineGap) - cell.textLeft)
					local nameText = fitTextToWidth(item.displayName, bodySize, nameMaxWidth)
					font:SetTextColor(1, 1, 1, 1)
					font:Print(nameText, cell.textLeft, cell.rowMidY, bodySize, "o")
					font:SetTextColor(0.78, 0.88, 1, 1)
					font:Print(rightText, cell.rightTextX, cell.rowMidY, 13 * fontScale, "or")
					font:SetTextColor(0.78, 0.78, 0.78, 1)
					font:Print(fitTextToWidth("Suggested now", metaSize, max(30, rowTextRight - cell.textLeft)), cell.textLeft, cell.rowMetaY, metaSize, "o")
				end
			end
		end
		font:End()
	else
		glColor(1, 1, 1, 1)
		glText("Build Suggestions", panelX + panelPadding, titleY, 15 * fontScale, "o")
		if visibleCount == 0 then
			if waitingForFactionDetection or not myFaction then
				if myTeamID then
					glText("Waiting for faction detection", panelX + panelPadding + 10, panelY + panelPadding + 27, helperSize, "o")
				else
					glText("Waiting for team detection", panelX + panelPadding + 10, panelY + panelPadding + 27, helperSize, "o")
				end
				glText("Profiles: " .. getProfileDisplayList(), panelX + panelPadding + 10, panelY + panelPadding + 10, 11 * fontScale, "o")
			elseif #suggestions == 0 then
				glText("All listed builds completed", panelX + panelPadding + 10, panelY + panelPadding + 14, helperSize, "o")
			else
				local nextEntry = nextUpcomingSuggestion(now)
				glText("No suggestions due yet", panelX + panelPadding + 10, panelY + panelPadding + 27, helperSize, "o")
				if nextEntry then
					glText("Next: " .. nextEntry.displayName .. " @ " .. formatClock(nextEntry.time), panelX + panelPadding + 10, panelY + panelPadding + 10, 12 * fontScale, "o")
				end
			end
		else
			for i = 1, visibleCount do
				local cell = suggestionCells[i]
				local item = cell.entry
				local rowTextRight = cell.closeLeft - rowLayout.rightGap
				if item.dynamic then
					local dynamicTag = "DYNAMIC"
					local dynamicTagWidth = getTextWidth(dynamicTag, tagSize)
					local nameMaxWidth = max(30, (rowTextRight - dynamicTagWidth - lineGap) - cell.textLeft)
					local nameText = fitTextToWidth(item.displayName, bodySize, nameMaxWidth)
					local metaText = fitTextToWidth(buildDynamicMetaLine(item), dynamicMetaSize, max(30, rowTextRight - cell.textLeft))
					glText(nameText, cell.textLeft, cell.rowMidY, bodySize, "o")
					glText(dynamicTag, cell.rightTextX, cell.rowMidY, tagSize, "or")
					glText(metaText, cell.textLeft, cell.rowMetaY, dynamicMetaSize, "o")
				else
					local rightText = formatClock(item.time)
					local rightTextWidth = getTextWidth(rightText, 13 * fontScale)
					local nameMaxWidth = max(30, (rowTextRight - rightTextWidth - lineGap) - cell.textLeft)
					local nameText = fitTextToWidth(item.displayName, bodySize, nameMaxWidth)
					glText(nameText, cell.textLeft, cell.rowMidY, bodySize, "o")
					glText(rightText, cell.rightTextX, cell.rowMidY, 13 * fontScale, "or")
					glText(fitTextToWidth("Suggested now", metaSize, max(30, rowTextRight - cell.textLeft)), cell.textLeft, cell.rowMetaY, metaSize, "o")
				end
			end
		end
	end
end

function widget:DrawScreen()
	if spIsGUIHidden() then
		clearRemoveButtonAreas()
		return
	end

	clearRemoveButtonAreas()

	local now = spGetGameSeconds()
	local visibleCount = collectVisibleSuggestions(now)
	panelWidth = getDesiredPanelWidth(visibleCount, now)
	clampPanelPositionForCount(visibleCount)

	local panelHeight = getPanelHeight(visibleCount)
	local panelTop = panelY + panelHeight
	local titleBottom = panelTop - panelPadding - panelTitleHeight

	glColor(0, 0, 0, 0.42)
	glRect(panelX, panelY, panelX + panelWidth, panelTop)
	glColor(0.12, 0.12, 0.12, 0.88)
	glRect(panelX + 1, panelY + 1, panelX + panelWidth - 1, panelTop - 1)

	glColor(0.15, 0.24, 0.34, 0.9)
	glRect(panelX + 2, titleBottom, panelX + panelWidth - 2, panelTop - 2)

	if visibleCount > 0 then
		layoutVisibleSuggestionCells(panelHeight, visibleCount)
		for i = 1, suggestionCellCount do
			local cell = suggestionCells[i]
			local item = cell.entry
			glColor(0.2, 0.2, 0.2, 0.34)
			glRect(cell.rowLeft, cell.rowBottom, cell.rowRight, cell.rowInnerTop)
			if item.dynamic then
				drawRectOutline(cell.rowLeft, cell.rowBottom, cell.rowRight, cell.rowInnerTop, 1.4, 1, 0.2, 0.2, 0.95)
			end
			drawIcon(item.unitDefID, cell.iconLeft, cell.iconBottom, cell.iconRight, cell.iconTop)
			drawRemoveButton(cell)
			addRemoveButtonArea(cell)
		end
	else
		suggestionCellCount = 0
		local hasUpcoming = (#suggestions > 0)
		if hasUpcoming then
			glColor(0.2, 0.24, 0.3, 0.22)
		else
			glColor(0.2, 0.35, 0.2, 0.22)
		end
		glRect(panelX + panelPadding, panelY + panelPadding, panelX + panelWidth - panelPadding, titleBottom - 6)
	end

	drawPanelText(panelHeight, visibleCount, now)
	glColor(1, 1, 1, 1)
end
