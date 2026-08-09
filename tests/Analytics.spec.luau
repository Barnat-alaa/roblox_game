--!strict
-- Contract tests for the Roblox analytics mapping.
--
-- Every rule here fails SILENTLY on the live API: a custom field under a key that
-- is not in `Enum.AnalyticsCustomFieldKeys` is accepted, warns nothing in Studio,
-- and simply never appears on the dashboard. A pcall cannot detect
-- accepted-then-discarded, so the shapes are pinned down here instead.
--
-- MEASURED against the live API in Studio 2026-08-09: three custom-field slots,
-- and LogEconomyEvent arg #6 wants the transaction type's NAME (passing the
-- EnumItem warns "argument #6 expects a string, but EnumItem was passed").

return function()
	local ReplicatedStorage = game:GetService("ReplicatedStorage")
	local AnalyticsMap = require(ReplicatedStorage.Shared.Utilities.AnalyticsMap)
	local Analytics = require(ReplicatedStorage.Shared.Config.Analytics)

	local function countKeys(t: { [string]: any }?): number
		if t == nil then
			return 0
		end
		local n = 0
		for _ in t do
			n += 1
		end
		return n
	end

	describe("Custom field slots", function()
		it("are exactly the three keys Roblox accepts, in Value order", function()
			local keys = AnalyticsMap.fieldKeys()
			expect(#keys).to.equal(3)
			expect(keys[1]).to.equal("CustomField01")
			expect(keys[2]).to.equal("CustomField02")
			expect(keys[3]).to.equal("CustomField03")
		end)

		it("never emits more fields than there are slots", function()
			local fields = AnalyticsMap.customFields("unlisted_event", {
				a = 1,
				b = 2,
				c = 3,
				d = 4,
				e = 5,
			})
			expect(countKeys(fields)).to.equal(3)
		end)

		it("only ever uses slot names, never the caller's param names", function()
			local fields = AnalyticsMap.customFields("customer_served", { recipe = "espresso" })
			expect(fields).to.be.ok()
			expect((fields :: any).recipe).to.equal(nil)
			expect((fields :: any).CustomField01).to.equal("espresso")
		end)

		it("returns nil rather than an empty table when nothing is sendable", function()
			expect(AnalyticsMap.customFields("x", {})).to.equal(nil)
			expect(AnalyticsMap.customFields("x", nil)).to.equal(nil)
			-- A table value cannot be a custom field; it must be dropped, not
			-- stringified into "table: 0x...".
			expect(AnalyticsMap.customFields("x", { nested = { 1, 2 } })).to.equal(nil)
		end)
	end)

	describe("Field ordering", function()
		it("follows Config.fieldOrder so a slot means the same thing every time", function()
			-- customer_served is declared as { recipe, coins, tip }.
			local fields = AnalyticsMap.customFields(
				"customer_served",
				{ tip = 3, coins = 12, recipe = "tea" }
			)
			expect((fields :: any).CustomField01).to.equal("tea")
			expect((fields :: any).CustomField02).to.equal("12")
			expect((fields :: any).CustomField03).to.equal("3")
		end)

		it("is deterministic (alphabetical) for events Config does not declare", function()
			local first = AnalyticsMap.customFields("unlisted_event", { zebra = 1, alpha = 2 })
			local second = AnalyticsMap.customFields("unlisted_event", { alpha = 2, zebra = 1 })
			expect((first :: any).CustomField01).to.equal("2") -- alpha
			expect((second :: any).CustomField01).to.equal("2")
		end)

		it("does not leave a gap when a declared param is absent", function()
			-- coins missing: recipe must still take slot 1 and tip slide up to 2.
			local fields = AnalyticsMap.customFields("customer_served", { recipe = "tea", tip = 3 })
			expect((fields :: any).CustomField01).to.equal("tea")
			expect((fields :: any).CustomField02).to.equal("3")
			expect((fields :: any).CustomField03).to.equal(nil)
		end)

		it("still forwards an undeclared param in a leftover slot", function()
			local fields =
				AnalyticsMap.customFields("customer_served", { recipe = "tea", surprise = "new" })
			expect((fields :: any).CustomField01).to.equal("tea")
			expect((fields :: any).CustomField02).to.equal("new")
		end)
	end)

	describe("Scalar coercion", function()
		it("prints whole numbers without a decimal tail", function()
			-- Otherwise the dashboard buckets 12 and 12.0 separately.
			expect(AnalyticsMap.scalar(12)).to.equal("12")
			expect(AnalyticsMap.scalar(12.5)).to.equal("12.5")
		end)

		it("maps booleans to words, not to 1/0", function()
			expect(AnalyticsMap.scalar(true)).to.equal("true")
			expect(AnalyticsMap.scalar(false)).to.equal("false")
		end)

		it("truncates rather than dropping an over-long value", function()
			local long = string.rep("x", Analytics.maxFieldLength + 40)
			local out = AnalyticsMap.scalar(long)
			expect(out).to.be.ok()
			expect(#(out :: string)).to.equal(Analytics.maxFieldLength)
		end)

		it("drops empties and non-scalars", function()
			expect(AnalyticsMap.scalar("")).to.equal(nil)
			expect(AnalyticsMap.scalar(nil)).to.equal(nil)
			expect(AnalyticsMap.scalar({})).to.equal(nil)
		end)
	end)

	describe("Numeric value", function()
		it("is taken from the key Config nominates", function()
			expect(AnalyticsMap.value("customer_served", { coins = 12, tip = 3 })).to.equal(12)
		end)

		it("is nil for an event with no nominated key", function()
			expect(AnalyticsMap.value("unlisted_event", { coins = 12 })).to.equal(nil)
		end)

		it("rejects NaN and infinity, which would render as garbage", function()
			expect(AnalyticsMap.value("customer_served", { coins = 0 / 0 })).to.equal(nil)
			expect(AnalyticsMap.value("customer_served", { coins = math.huge })).to.equal(nil)
			expect(AnalyticsMap.value("customer_served", { coins = -math.huge })).to.equal(nil)
		end)

		it("is nil when the nominated key is absent or unparseable", function()
			expect(AnalyticsMap.value("customer_served", { tip = 3 })).to.equal(nil)
			expect(AnalyticsMap.value("customer_served", { coins = "lots" })).to.equal(nil)
		end)
	end)

	describe("Primary funnel", function()
		it("maps each declared event to its 1-based step", function()
			for index, step in Analytics.primaryFunnel.steps do
				local number, name = AnalyticsMap.funnelStep(step.event)
				expect(number).to.equal(index)
				expect(name).to.equal(step.name)
			end
		end)

		it("is nil for an event that is not a funnel step", function()
			local number = AnalyticsMap.funnelStep("customer_served")
			expect(number).to.equal(nil)
		end)

		it("starts at step 1 — Roblox rejects step 0", function()
			local number = AnalyticsMap.funnelStep(Analytics.primaryFunnel.steps[1].event)
			expect(number).to.equal(1)
		end)

		it("names every step uniquely, so the report is readable", function()
			local seenEvent, seenName = {}, {}
			for _, step in Analytics.primaryFunnel.steps do
				expect(seenEvent[step.event]).to.equal(nil)
				expect(seenName[step.name]).to.equal(nil)
				seenEvent[step.event] = true
				seenName[step.name] = true
			end
		end)
	end)

	describe("Economy events", function()
		it("resolves every configured sku to a REAL transaction type name", function()
			-- The live API takes this as a free string and silently accepts a
			-- typo, so the enum is the only thing that can catch one.
			local valid: { [string]: boolean } = {}
			for _, item in Enum.AnalyticsEconomyTransactionType:GetEnumItems() do
				valid[item.Name] = true
			end
			for sku, name in Analytics.economy.transactionType do
				expect(valid[name]).to.equal(true)
				expect(AnalyticsMap.transactionType(sku)).to.equal(name)
			end
			expect(valid[Analytics.economy.defaultTransactionType]).to.equal(true)
		end)

		it("falls back to the default for an unnamed or unknown flow", function()
			local default = Analytics.economy.defaultTransactionType
			expect(AnalyticsMap.transactionType(nil)).to.equal(default)
			expect(AnalyticsMap.transactionType("never_heard_of_it")).to.equal(default)
		end)

		it("never reports an empty sku", function()
			expect(AnalyticsMap.sku(nil)).to.equal(Analytics.economy.unknownSku)
			expect(AnalyticsMap.sku("")).to.equal(Analytics.economy.unknownSku)
			expect(AnalyticsMap.sku("session_gift")).to.equal("session_gift")
		end)
	end)
end
