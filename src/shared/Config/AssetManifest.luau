--!strict
-- Creator Store asset manifest (Step S1). Maps our logical asset keys to the
-- Roblox Creator Store IDs the owner picked, so AssetLibraryService can load,
-- sanitise (strip ALL scripts), rescale and cache them at boot — with the
-- procedural greybox always kept as fallback. Every ID here is logged in
-- docs/ASSET_LICENSES.md. Nothing that failed vetting (IP-named, unauthorised,
-- ragdoll/death scripts, duplicates) is listed. See docs/ASSET_SHOPPING_LIST.md.

export type FurnitureAsset = {
	assetId: number,
	name: string,
	-- Scale by TARGET HEIGHT (studs) to preserve real-world proportions, then
	-- clamp the horizontal span so nothing overflows its grid footprint.
	height: number,
	maxSpan: number, -- max horizontal studs after scaling (grid footprint cap)
	yaw: number?, -- degrees added at placement to align the imported model's visible front
	liftY: number?, -- studs above the floor (wall art, clocks, hanging lamps)
	flat: boolean?, -- rugs/mats: scale by SPAN (not height) and lay the thin axis down
	widen: number?, -- non-uniform stretch of the LONGEST horizontal axis (wider counter)
	deepen: number?, -- same, on the SHORT horizontal axis (a counter too thin for its cell)
}

export type WorldAsset = {
	assetId: number,
	name: string,
	height: number, -- target height in studs
	split: boolean?, -- pack: cache each child model as a separate variant
}

export type PropAsset = {
	assetId: number,
	name: string,
	fit: number, -- longest-axis target in studs (small tabletop props)
}

export type RetroPropSelection = {
	sourceName: string,
	fit: number,
}

local AssetManifest = {
	-- MEASURED AGAINST A PLAYER, 2026-08-06.
	--
	-- This used to be a global multiplier on every `height` and `maxSpan`, nudged
	-- 1.5 → 1.8 → 2.2 chasing "make it bigger". That was the wrong instrument: it
	-- scaled a chair and a wall clock by the same factor and had no idea what
	-- either was, so the café ended up with a painting **305% of a person's
	-- height**, a table at 185% and a chair at 123% — furniture taller than the
	-- customers sitting on it.
	--
	-- It is now **1.0**, and every `height` below is the piece's REAL rendered
	-- height in studs. A player measures 5.90 studs (R15) and reads as ~1.75 m, so
	-- 1 metre ≈ 3.37 studs — every figure below is a real-world dimension put
	-- through that. A chair is 0.90 m, a table 0.75 m, a counter 1.10 m.
	--
	-- Keep it at 1.0. If something needs resizing, change THAT piece's height to
	-- the real dimension it should have; a global multiplier cannot know the
	-- difference between a stool and a lamp post.
	displayScale = 1.0,

	-- Furniture: replaces the matching catalogId's procedural builder when the
	-- template loads. Keys MUST match Config/Furniture catalog ids. Heights are
	-- REAL-WORLD heights in studs at 3.37 studs per metre, so every piece stands
	-- correctly beside a 5.90-stud player. Nothing here is a fudge factor.
	furniture = {
		coffee_machine = {
			assetId = 122811151607354,
			name = "Coffee Machine Espresso (Crazer1Shifteru1Soni)",
			height = 3.29,
			maxSpan = 13.13,
		},
		oven = {
			assetId = 2866867999,
			name = "Ze pizza oven (Frenzzyy)",
			height = 7.01,
			maxSpan = 22.88,
		},
		counter = {
			assetId = 8509855137,
			name = "Counter and Cash Register (oceanicwavss)",
			height = 4.82,
			maxSpan = 68.64,
			yaw = 90, -- native long axis is on Z; rotate it onto the wide X span
			-- Stretch wider without making it taller (owner request). Measured in
			-- Studio: the normalised counter body is 9.38 studs long before this
			-- multiplier, and the seed counter's 6-cell footprint is 24 studs, so
			-- 24 / 9.38 = 2.56 makes the body actually FILL its footprint. At the
			-- old 2.1 it spanned only 19.7 studs, which left the espresso machine
			-- (placed at the footprint's right edge) hanging off the counter end.
			--
			-- A service bar's LENGTH is set by its 6-cell footprint, not by its
			-- height, so this stretches the long axis only. It used to be divided
			-- by the old global displayScale to undo it; with that gone it is
			-- simply the multiplier that fills 24 studs.
			widen = 2.6,
			-- The body imports only ~3.1 studs deep inside a 4-stud cell, so
			-- appliances standing on it hung off the front and back. Fills the
			-- cell depth instead (KNOWN_ISSUES: "needs a `deepen` companion").
			deepen = 3.9 / 3.1,
		},
		chair_wood = {
			assetId = 14269301866,
			name = "Realistic Chair (Chuba7)",
			height = 3.94,
			maxSpan = 9.75,
			yaw = 180, -- native back is -Z; flip it to match the game's +Z chair back
		},
		-- Priorité 4 interior (owner haul 2026-07-17):
		painting_wall = {
			assetId = 100568868323466,
			name = "Desert Painting (owner pick)",
			height = 3.03,
			maxSpan = 24.45,
			liftY = 4.6,
		},
		menu_board = {
			assetId = 105938474697422,
			name = "Cafe Menu Board",
			height = 5.56,
			maxSpan = 11.85,
		},
		ceiling_lamp = {
			assetId = 98590526337131,
			name = "Ceiling Lamp Modern",
			height = 2.28,
			maxSpan = 11.25,
			liftY = 8.2,
		},
		shelf_plants = {
			assetId = 115524597372020,
			name = "Garden Shelf Decor",
			height = 2.28,
			maxSpan = 24.45,
		},
		shelf_wall = {
			assetId = 71513583918977,
			name = "Wall Shelf Bookshelf",
			height = 2.03,
			maxSpan = 24.45,
			liftY = 4.6,
		},
		wall_clock = {
			assetId = 121238777618172,
			name = "Regulator Wall Clock",
			height = 1.77,
			maxSpan = 11.25,
			liftY = 5.6,
		},
		curtains = {
			assetId = 129812037524677,
			name = "Window Curtains",
			height = 8.6,
			maxSpan = 24.45,
			liftY = 2.6,
		},
		booth_diner = {
			assetId = 8740051429,
			name = "Diner Booth",
			height = 5.25,
			maxSpan = 32.63,
		},
		bar_stool = {
			assetId = 127833501873867,
			name = "Bar Stool",
			height = 4.38,
			maxSpan = 9.1,
		},
		coat_rack = {
			assetId = 18647331589,
			name = "Coat Hanger",
			height = 8.6,
			maxSpan = 10.5,
		},
		cake_display = {
			assetId = 175775615,
			name = "Cake Display Case",
			height = 5.92,
			maxSpan = 21.19,
		},
		-- Owner haul 2026-07-19 — the last 5 greybox shop items get real models.
		prep_station = {
			assetId = 100119851703802,
			name = "Kitchen Counter/Prep (owner pick)",
			height = 4.16,
			maxSpan = 21.71,
		},
		table_round = {
			assetId = 2052055475,
			name = "Glass Table (owner pick)",
			height = 3.29,
			-- One cell wide, matching the 1x1 footprint (displayScale then
			-- grows it to fill the space between the chairs).
			maxSpan = 9.75,
		},
		plant_small = {
			assetId = 111366669245364,
			name = "Low Poly Potted Plant",
			height = 3.54,
			maxSpan = 11.25,
		},
		lamp_floor = {
			assetId = 101194656934237,
			name = "Floor Lamp (owner pick)",
			height = 7.83,
			maxSpan = 10.5,
		},
		rug_round = {
			assetId = 12141085266,
			name = "KotSS Carpet (owner pick)",
			height = 0.15,
			-- A rug is the one piece sized by SPAN, not height (`flat`), so maxSpan IS
			-- its diameter. Scaling it with the old global multiplier left it 16.7
			-- studs across a 2x2 (8-stud) footprint — a rug wider than the room's
			-- walkway. 9.5 gives the slight overhang a rug should have under a table.
			maxSpan = 14.25,
			flat = true,
		},
		-- ————— Owner haul 2026-08-06 —————
		-- Wall art. `liftY` puts them at eye height like painting_wall; `yaw`
		-- corrects models whose flat face is not on the game's +Z.
		painting_classic = {
			assetId = 13018552064,
			name = "Painting (Creator Store, owner pick)",
			height = 3.03,
			maxSpan = 24.45,
			liftY = 4.6,
		},
		painting_spirit = {
			assetId = 5109258069,
			name = "Spirit Painting (Creator Store, owner pick)",
			height = 3.03,
			maxSpan = 24.45,
			liftY = 4.6,
			-- Imports thin-on-Z; painting_wall and the rest are thin-on-X, so turn
			-- it to match or it hangs edge-on to the wall (measured).
			yaw = 90,
		},
		painting_floppa = {
			assetId = 9561643580,
			name = "Floppa Painting (Creator Store, owner pick)",
			height = 3.03,
			maxSpan = 24.45,
			liftY = 4.6,
		},
		painting_rock = {
			assetId = 8778226356,
			name = "The Rock Painting (Creator Store, owner pick)",
			height = 3.03,
			maxSpan = 24.45,
			liftY = 4.6,
			-- No yaw: it imports thin-on-X, which is already the pose painting_wall
			-- hangs in. Turning it would be the thing that puts it edge-on.
		},
		menu_cafe = {
			assetId = 73299412019596,
			name = "Cafe Menu Decor (Creator Store, owner pick)",
			height = 4.54,
			maxSpan = 21.75,
		},
		table_bistro = {
			assetId = 530919922,
			name = "Table and Chair (Creator Store, owner pick)",
			height = 3.29,
			maxSpan = 10.27,
		},
		table_cloth = {
			assetId = 92963919667541,
			name = "Dining Table Cloth Decor (Creator Store, owner pick)",
			height = 3.42,
			maxSpan = 10.27,
		},
		chair_metal = {
			assetId = 12546134258,
			name = "Metal Chair (Creator Store, owner pick)",
			height = 3.72,
			maxSpan = 9.75,
		},
		chair_royal = {
			assetId = 78583546266567,
			name = "Royal Chair Throne (Creator Store, owner pick)",
			height = 5.92,
			maxSpan = 10.27,
		},
		-- SETS. These import LONG on Z, which already matches their 2-wide x
		-- 3-deep footprint, so they take NO yaw — turning them put the run of
		-- chairs across the 2-cell width and they overhung into the next table
		-- (measured 17.8 and 21.1 studs across an 8-stud span). maxSpan then
		-- keeps a set near its own 12-stud footprint.
		set_cafe_two = {
			assetId = 126872456798804,
			name = "Cafe Table Chair Relax (Creator Store, owner pick)",
			height = 4.16,
			maxSpan = 16.9,
		},
		set_fancy_two = {
			assetId = 120624052,
			name = "Fancy Restaurant Table and two Chairs (Creator Store, owner pick)",
			height = 4.16,
			maxSpan = 16.9,
		},
		set_diner_four = {
			assetId = 137409419953709,
			name = "Restaurant Table Set (Creator Store, owner pick)",
			height = 4.16,
			maxSpan = 18.33,
		},
	} :: { [string]: FurnitureAsset },

	-- World dressing (garden + street + plaza), applied automatically by
	-- CafeService — not buyable items. Procedural fallback everywhere.
	world = {
		flowers = { assetId = 108093169082433, name = "Plants and Flowers pack", height = 2.6 },
		hedge = { assetId = 128530453132742, name = "Remastered Bush", height = 3.4 },
		garden_bench = { assetId = 111807972344737, name = "Low Poly Bench", height = 3.2 },
		lantern = { assetId = 77070881706017, name = "Lamp post (owner pick)", height = 9 },
		tree = {
			assetId = 111344033786189,
			name = "Low Poly Tree Pack",
			height = 11,
			split = true,
		},
		street_lamp = { assetId = 96506787384113, name = "Low Poly Lamppost", height = 11 },
		mailbox = { assetId = 118252021806923, name = "Mailbox Classic", height = 4 },
		fountain = { assetId = 5477511653, name = "Fancy fountain with benches", height = 12 },
		hydrant = { assetId = 116893320502654, name = "Fire Hydrant", height = 2.8 },
	} :: { [string]: WorldAsset },

	-- Single-instance decor loaded by ID for a specific feature (not buyable,
	-- not auto-dressed). Scaled by `fit` (longest axis) so FLAT meshes stay
	-- flat. AssetLibraryService exposes GetDecor(key).
	decor = {
		-- Replaces the procedural brown splat with a real spill mesh (dirt).
		dirt = { assetId = 9738324539, name = "Spill puddle MeshPart", fit = 3.4 },
		-- Neon "Coffee Cup" sign mounted on each café's exterior facade.
		cafe_sign = {
			assetId = 83710614887731,
			name = "Neon Coffee Cup Sign (owner pick)",
			fit = 4.5,
		},
	} :: { [string]: PropAsset },

	-- Food/drink props, keyed by recipe CATEGORY, shown on counters and diner
	-- plates in place of the old coloured cylinders.
	props = {
		Coffee = {
			assetId = 134685565050613,
			name = "Coffee packaging cup (owner pick)",
			fit = 1.4,
		},
		Tea = { assetId = 6169001071, name = "Cup of Tea (Jellywelly666)", fit = 1.3 },
		Pastry = { assetId = 9500111031, name = "[PBR] Croissant (ordinarytyson)", fit = 1.6 },
		Sandwich = { assetId = 2528907852, name = "Sandwich on plate (magaia10)", fit = 1.8 },
	} :: { [string]: PropAsset },

	-- The owner-approved retro pack is a 118-mesh model, not a set of flat UI
	-- icons. AssetLibraryService loads it once, strips its five scripts, and
	-- extracts only these small food meshes as recipe-specific counter/plate
	-- props. Existing category props remain the fallback if the pack fails.
	retroPropPack = {
		assetId = 134670664555156,
		name = "Retro Food Pack - Old Roblox Meshes",
		recipes = {
			espresso = { sourceName = "Starblox Coffee", fit = 1.3 },
			cappuccino = { sourceName = "Hot Chocolate With Marshmellow Faces", fit = 1.3 },
			tea = { sourceName = "Teapot", fit = 1.35 },
			croissant = { sourceName = "8-bit Donut", fit = 1.5 },
			sandwich = { sourceName = "Cheeseburger", fit = 1.7 },
			latte = { sourceName = "Chocolate Milk", fit = 1.3 },
			muffin = { sourceName = "Muffin", fit = 1.45 },
			iced_tea = { sourceName = "Bloxiade", fit = 1.3 },
			fruit_salad = { sourceName = "Fruit Bowl", fit = 1.65 },
			mocha = { sourceName = "Hot Chocolate", fit = 1.3 },
			cinnamon_roll = { sourceName = "Pancakes", fit = 1.5 },
			club_sandwich = { sourceName = "Double Cheeseburger", fit = 1.75 },
			slow_roast = { sourceName = "Pirate Cup", fit = 1.35 },
			quiche = { sourceName = "Apple Pie", fit = 1.55 },
		} :: { [string]: RetroPropSelection },
	},

	-- Customer appearance donors: real clothed rigs (R6/R15). One is picked at
	-- random per walk-in; our name tag + order bubble + walk logic are attached.
	customerRigs = {
		{ assetId = 7315192066, name = "Walking and talking NPC (Victional101)" },
		{ assetId = 7907970704, name = "Walking NPC (ARISTOKRAT1CHE)" },
		{ assetId = 8243272714, name = "Mom's NPC (RAMAS_RMZ)" },
		{ assetId = 75156750439794, name = "NPC Civilian (BlazePixelAce3480)" },
	},

	-- Staff rigs, keyed by our crew role. POLICY (owner, 2026-07-16): staff use
	-- only rigs proven to WALK correctly — the modern bases the customers use.
	-- The old "waiter" kit (154539270) slid/teleported and is permanently
	-- rejected. Waiter/Cleaner borrow customer bases and get a role-coloured
	-- uniform apron on top (StaffService); shop dedicated rigs later via
	-- docs/ASSET_SHOPPING_LIST.md. Any rig that fails the walk-capability gate
	-- in AssetLibraryService falls back to the procedural chibi.
	staff = {
		-- The barista kit (139800912587260) had a 5/6-joint skeleton and
		-- limped — rejected by the walk gate; Mia uses a verified base + apron.
		Barista = { assetId = 7315192066, name = "Walking NPC base (Victional101)" },
		Cook = { assetId = 108490018615318, name = "Chef NPC (TurboTigerByte2002)" },
		-- Butler: R15, complete 15/15 skeleton, zero scripts — Noah's real look.
		Waiter = { assetId = 3230955000, name = "Butler (Verdonis)" },
		-- The maid rig (14466134917) walked/looked worse in play than the Mom
		-- base — owner reverted it 2026-07-20. Pia is back on the verified Mom
		-- base + green apron.
		Cleaner = { assetId = 8243272714, name = "Mom's NPC base (RAMAS_RMZ)" },
	},

	-- VIP: the brainrot celebrity guest (owner-chosen 2026-07-26). NOT a rig — it
	-- has an AnimationController and no Humanoid — so it loads as a scaled prop and
	-- VipService welds it onto an invisible Humanoid to walk it. Scripts stripped
	-- on load like every asset.
	-- height must stay in step with Config/Vip.modelHeight (P3 raised both 3 → 5.5).
	vip = { assetId = 112586636995159, height = 5.5, name = "67 Brainrot (working)" },
}

return AssetManifest
