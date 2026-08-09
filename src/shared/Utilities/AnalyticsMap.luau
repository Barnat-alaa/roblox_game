--!strict
-- Pure translation from this game's free-form analytics params into the shapes
-- Roblox's AnalyticsService actually accepts.
--
-- It lives in a pure module for the same reason `BoostMath` does: every rule here
-- fails SILENTLY on the live API (a malformed custom field is dropped with at
-- most an Output warning), so the only honest way to know it is right is to
-- assert it without a DataModel. See tests/Analytics.spec.luau.

local Analytics = require(script.Parent.Parent.Config.Analytics)

local AnalyticsMap = {}

-- The three slots Roblox allows, lowest Value first. Sorted rather than taken in
-- iteration order because `GetEnumItems()` makes no ordering promise, and a
-- shuffled mapping would quietly relabel every field on the dashboard.
local FIELD_KEYS: { string } = (function()
	local items = Enum.AnalyticsCustomFieldKeys:GetEnumItems()
	table.sort(items, function(a, b)
		return a.Value < b.Value
	end)
	local names = {}
	for _, item in items do
		table.insert(names, item.Name)
	end
	return names
end)()

-- Exposed so the spec can assert the slot names and count, which is the one part
-- of this file that a Roblox-side change could break without any local signal.
function AnalyticsMap.fieldKeys(): { string }
	return table.clone(FIELD_KEYS)
end

-- Roblox custom fields are strings. Anything that cannot be represented as a
-- short scalar is dropped rather than stringified into noise like "table: 0x…".
local function scalar(value: any): string?
	local t = typeof(value)
	local text: string
	if t == "string" then
		text = value
	elseif t == "number" then
		-- Whole floats print as "12" rather than "12.0", so the dashboard groups
		-- 12 and 12.0 as one bucket instead of two.
		text = if value % 1 == 0 then string.format("%d", value) else tostring(value)
	elseif t == "boolean" then
		text = if value then "true" else "false"
	else
		return nil
	end
	if text == "" then
		return nil
	end
	local limit = Analytics.maxFieldLength
	if #text > limit then
		text = string.sub(text, 1, limit)
	end
	return text
end

AnalyticsMap.scalar = scalar

-- The order params are assigned to CustomField01/02/03. A declared order in
-- Config wins; otherwise alphabetical, which is at least deterministic across
-- runs (a raw pairs() walk is not, and would scatter one param across all three
-- slots over a session).
local function orderedKeys(eventName: string, params: { [string]: any }): { string }
	local declared = (Analytics.fieldOrder :: any)[eventName]
	if typeof(declared) == "table" then
		local keys = {}
		for _, key in declared do
			if params[key] ~= nil then
				table.insert(keys, key)
			end
		end
		-- Anything the call site passed but Config did not anticipate still gets a
		-- chance at a leftover slot, so a new param is visible before someone
		-- remembers to declare it.
		local extras = {}
		for key in params do
			if not table.find(declared, key) then
				table.insert(extras, key)
			end
		end
		table.sort(extras)
		for _, key in extras do
			table.insert(keys, key)
		end
		return keys
	end
	local keys = {}
	for key in params do
		table.insert(keys, key)
	end
	table.sort(keys)
	return keys
end

-- nil (not an empty table) when there is nothing to send: Roblox treats an empty
-- table and a missing argument the same, and nil is the cheaper call.
function AnalyticsMap.customFields(
	eventName: string,
	params: { [string]: any }?
): { [string]: string }?
	if typeof(params) ~= "table" then
		return nil
	end
	local fields: { [string]: string } = {}
	local used = 0
	for _, key in orderedKeys(eventName, params) do
		if used >= #FIELD_KEYS then
			break
		end
		local text = scalar(params[key])
		if text ~= nil then
			used += 1
			-- The KEY is Roblox's slot name; the param name is lost, so the
			-- dashboard column is only meaningful alongside Config.fieldOrder.
			fields[FIELD_KEYS[used]] = text
		end
	end
	if used == 0 then
		return nil
	end
	return fields
end

-- The numeric `value` argument of LogCustomEvent — the only part the dashboard
-- can sum or average.
function AnalyticsMap.value(eventName: string, params: { [string]: any }?): number?
	if typeof(params) ~= "table" then
		return nil
	end
	local key = (Analytics.valueKey :: any)[eventName]
	if typeof(key) ~= "string" then
		return nil
	end
	local raw = tonumber(params[key])
	if raw == nil or raw ~= raw then
		return nil
	end
	-- Infinity would be accepted and then render as garbage.
	if raw == math.huge or raw == -math.huge then
		return nil
	end
	return raw
end

-- Which primary-funnel step, if any, this event represents. Returns the 1-based
-- step number and its dashboard name.
function AnalyticsMap.funnelStep(eventName: string): (number?, string?)
	local funnel = Analytics.primaryFunnel
	if not funnel.enabled then
		return nil, nil
	end
	for index, step in funnel.steps do
		if step.event == eventName then
			return index, step.name
		end
	end
	return nil, nil
end

-- Enum.AnalyticsEconomyTransactionType NAME for a coin flow. Always a string —
-- passing the EnumItem itself is silently rejected by the live API (arg #6).
function AnalyticsMap.transactionType(sku: string?): string
	local economy = Analytics.economy
	if typeof(sku) == "string" then
		local declared = (economy.transactionType :: any)[sku]
		if typeof(declared) == "string" then
			return declared
		end
	end
	return economy.defaultTransactionType
end

function AnalyticsMap.sku(sku: string?): string
	if typeof(sku) == "string" and sku ~= "" then
		return sku
	end
	return Analytics.economy.unknownSku
end

return AnalyticsMap
