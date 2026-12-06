-- HoT AutoScrap
-- Automatically scraps equipment in the HoT forge.
-- Requires the Hour of Twilight client (Crafting scrap API).

local ADDON_NAME = ... or "HoTAutoScrap"
local IS_HOT = type(CraftingIsOpen) == "function"

local PREFIX = "|cff33ff99HoT AutoScrap:|r "
local SCRAP_SLOTS = 9
local QUALITY_MIN, QUALITY_MAX = 1, 5
local TICK_INTERVAL = 0.10
local MONITOR_INTERVAL = 0.50

-- HoT: these items exist only to be scrapped and have no other use, so they are
-- always taken regardless of the quality/gem selection.
local ALWAYS_SCRAP = {
	[59944] = true, -- Prismatic Repertoire
	[98174] = true, -- Rusted Relic
}
local GEM_CLASS = ITEM_CLASS_GEMS or "Gem"

-- Only these equipment locations count as "gear".
-- Shirts, tabards, bags, ammo and non-equippable items are left alone.
local EQUIP_SLOTS = {
	INVTYPE_HEAD = true,
	INVTYPE_NECK = true,
	INVTYPE_SHOULDER = true,
	INVTYPE_CHEST = true,
	INVTYPE_WAIST = true,
	INVTYPE_LEGS = true,
	INVTYPE_FEET = true,
	INVTYPE_WRIST = true,
	INVTYPE_HAND = true,
	INVTYPE_FINGER = true,
	INVTYPE_TRINKET = true,
	INVTYPE_CLOAK = true,
	INVTYPE_ROBE = true,
	INVTYPE_WEAPON = true,
	INVTYPE_2HWEAPON = true,
	INVTYPE_WEAPONMAINHAND = true,
	INVTYPE_WEAPONOFFHAND = true,
	INVTYPE_SHIELD = true,
	INVTYPE_RANGED = true,
	INVTYPE_RANGEDRIGHT = true,
	INVTYPE_HOLDABLE = true,
	INVTYPE_RELIC = true,
}

local db
local frame, statusText, startButton, stopButton
local UpdateStatus, ShowWindow, HideWindow, StartAutomation, EndAutomation

-- Automation state
local running = false
local state = "idle" -- idle | fill | scrap | waiting | clearing
local stateText = ""
local waitTimer = 0
local busyTimer = 0
local clearTries = 0
local slotsUsed = 0
local totalScrapped = 0
local blacklist = {}
local windowSuppressed = false

local autoFrame = CreateFrame("Frame")
autoFrame:Hide()

local monitor = CreateFrame("Frame")
local eventFrame = CreateFrame("Frame")

---------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------

local function Msg(text)
	print(PREFIX .. text)
end

local QUALITY_NAMES = {
	[1] = "Common",
	[2] = "Uncommon",
	[3] = "Rare",
	[4] = "Epic",
	[5] = "Legendary",
}

local function QualityName(quality)
	return QUALITY_NAMES[quality] or ("Quality " .. quality)
end

local function QualityColor(quality)
	local r, g, b
	if GetItemQualityColor then
		r, g, b = GetItemQualityColor(quality)
	end
	if not r then
		local colors = ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[quality]
		if colors then
			r, g, b = colors.r, colors.g, colors.b
		end
	end
	return r or 1, g or 1, b or 1
end

local function IsEquipment(equipLoc)
	return equipLoc ~= nil and EQUIP_SLOTS[equipLoc] == true
end

local function NormalizeEntry(entry)
	if type(entry) == "number" then
		return entry
	end
	if type(entry) == "string" then
		return tonumber(entry) or tonumber(string.match(entry, "item:(%d+)"))
	end
	return nil
end

local function ToNumber(value)
	if type(value) == "number" then
		return value
	end
	if type(value) == "string" then
		return tonumber(value) or 0
	end
	if type(value) == "table" then
		return #value
	end
	return 0
end

local function HasSelectedQuality()
	if db and db.gems then
		return true
	end
	for quality = QUALITY_MIN, QUALITY_MAX do
		if db and db.qualities[quality] then
			return true
		end
	end
	return false
end

local function InitDB()
	HoTAutoScrapDB = HoTAutoScrapDB or {}
	db = HoTAutoScrapDB
	db.qualities = db.qualities or {}
	-- HoT has no Poor (0) or Artifact (6) items; drop old saved entries.
	db.qualities[0] = nil
	db.qualities[6] = nil
	if db.gems == nil then
		db.gems = false
	end
	for quality = QUALITY_MIN, QUALITY_MAX do
		if db.qualities[quality] == nil then
			db.qualities[quality] = false
		end
	end
	if db.pos and (not db.pos.point or not db.pos.relPoint) then
		db.pos = nil
	end
	windowSuppressed = false
end

---------------------------------------------------------------------------
-- Bag scanning
---------------------------------------------------------------------------

local function BuildCandidates()
	local list = {}
	if not db then
		return list
	end

	local maxBag = NUM_BAG_SLOTS or 4
	for bag = 0, maxBag do
		local numSlots = GetContainerNumSlots(bag) or 0
		for slot = 1, numSlots do
			local _, count, locked, quality, _, _, link = GetContainerItemInfo(bag, slot)
			if link and count and count > 0 and not locked then
				local name, _, itemQuality, itemLevel, _, itemClass, _, _, equipLoc = GetItemInfo(link)
				if name then
					if quality == nil then
						quality = itemQuality
					end
					local itemID = tonumber(string.match(link, "item:(%d+)"))
					local isGem = (itemClass == GEM_CLASS) or (itemClass == "Gem")
					-- HoT: always-scrap items ignore quality and equipment filters; gems
					-- are included when the "Gems" checkbox is ticked.
					local wanted = ALWAYS_SCRAP[itemID]
						or (isGem and db.gems)
						or (db.qualities[quality] and IsEquipment(equipLoc))
					if itemID and quality and not blacklist[itemID] and wanted then
						list[#list + 1] = {
							bag = bag,
							slot = slot,
							id = itemID,
							quality = quality,
							ilevel = itemLevel or 0,
						}
					end
				end
			end
		end
	end

	table.sort(list, function(a, b)
		if a.quality ~= b.quality then
			return a.quality < b.quality
		end
		if a.ilevel ~= b.ilevel then
			return a.ilevel < b.ilevel
		end
		if a.bag ~= b.bag then
			return a.bag < b.bag
		end
		return a.slot < b.slot
	end)

	return list
end

local function CountCandidates()
	return #BuildCandidates()
end

local function FindNextCandidate()
	local list = BuildCandidates()
	return list[1]
end

---------------------------------------------------------------------------
-- Automation
---------------------------------------------------------------------------

function EndAutomation(message, silent)
	if not running then
		return
	end

	running = false
	state = "idle"
	stateText = ""
	autoFrame:Hide()

	if IS_HOT and CraftingIsOpen and CraftingIsOpen() then
		if CursorHasItem() then
			ClearCursor()
		end
		if not (CraftingIsBusy and CraftingIsBusy()) and CraftingClearSlots then
			CraftingClearSlots(1)
		end
	end

	if not silent then
		Msg(message or ("Stopped. Scrapped " .. totalScrapped .. " item(s)."))
	end
	UpdateStatus()
end

function StartAutomation()
	if not IS_HOT then
		Msg("This addon requires the HoT client.")
		return
	end
	if not db then
		return
	end
	if running then
		return
	end
	if not CraftingIsOpen() then
		Msg("Please open the forge first.")
		ShowWindow(true)
		return
	end
	if CursorHasItem() then
		Msg("Please drop the item on your cursor first.")
		return
	end
	if CountCandidates() == 0 and (CraftingGetNumScrapItems() or 0) == 0 then
		Msg("No matching items found in your bags.")
		UpdateStatus()
		return
	end

	if CraftingGetMode() ~= 1 then
		CraftingSetMode(1)
	end

	blacklist = {}
	totalScrapped = 0
	busyTimer = 0
	clearTries = 0
	slotsUsed = CraftingGetNumScrapItems() or 0
	running = true
	state = "fill"
	stateText = "Looking for matching items ..."
	waitTimer = 0
	autoFrame:Show()
	Msg("Starting auto-scrap ...")
	UpdateStatus()
end

local function Tick()
	if not running then
		return
	end

	if not CraftingIsOpen() then
		EndAutomation("Forge closed.", false)
		return
	end

	if CraftingGetMode() ~= 1 then
		CraftingSetMode(1)
		return
	end

	if CursorHasItem() then
		ClearCursor()
		return
	end

	-- Watchdog: never hang forever if the server stops answering.
	if state == "waiting" or CraftingIsBusy() then
		busyTimer = busyTimer + TICK_INTERVAL
		if busyTimer > 20 then
			EndAutomation("Timeout: the forge is not responding.", false)
		end
		return
	end
	busyTimer = 0

	local apiNum = (CraftingGetNumScrapItems and CraftingGetNumScrapItems()) or 0
	local num = math.max(slotsUsed, apiNum)

	if state == "fill" then
		if num >= SCRAP_SLOTS then
			state = "scrap"
			stateText = "Scraping ..."
			UpdateStatus()
			return
		end

		local pick = FindNextCandidate()
		if not pick then
			state = "scrap"
			stateText = "Scraping ..."
			UpdateStatus()
			return
		end

		local _, count, locked, _, _, _, link = GetContainerItemInfo(pick.bag, pick.slot)
		if not link or not count or count <= 0 or locked then
			return
		end

		local itemID = tonumber(string.match(link, "item:(%d+)"))
		if itemID ~= pick.id then
			return
		end

		-- HoT: programmatic pickup for the scrap slot (not a bag button click handler).
		PickupContainerItem(pick.bag, pick.slot)
		if CursorHasItem() then
			local added = CraftingAddCursorScrapItem()
			if CursorHasItem() then
				-- Refused and still on the cursor.
				blacklist[pick.id] = true
				ClearCursor()
			elseif not added then
				-- Refused and returned to the bag.
				blacklist[pick.id] = true
			else
				slotsUsed = slotsUsed + 1
			end
		end
		stateText = "Filling slots ... (" .. math.min(slotsUsed, SCRAP_SLOTS) .. "/" .. SCRAP_SLOTS .. ")"
		UpdateStatus()
		return
	end

	if state == "scrap" then
		if num == 0 then
			if FindNextCandidate() then
				state = "fill"
				return
			end
			EndAutomation(nil, true)
			Msg("Done! Scrapped " .. totalScrapped .. " item(s).")
			return
		end

		if CraftingScrap() then
			state = "waiting"
			stateText = "Waiting for the server ..."
			UpdateStatus()
		else
			EndAutomation("Could not start the scrap.", false)
		end
		return
	end

	if state == "clearing" then
		if (CraftingGetNumScrapItems() or 0) == 0 then
			slotsUsed = 0
			clearTries = 0
			state = "fill"
			stateText = "Looking for matching items ..."
			UpdateStatus()
		else
			clearTries = clearTries + 1
			if clearTries > 30 then
				EndAutomation("Slots could not be cleared.", false)
				return
			end
			CraftingClearSlots(1)
		end
		return
	end
end

autoFrame:SetScript("OnUpdate", function(_, elapsed)
	if not running then
		return
	end
	waitTimer = waitTimer + elapsed
	if waitTimer < TICK_INTERVAL then
		return
	end
	waitTimer = 0
	Tick()
end)

local function OnScrapResult(code, scrapped, rejected)
	code = tonumber(code) or -1

	if not running then
		-- The player stopped while a request was pending: free the slots now.
		if IS_HOT and CraftingIsOpen() and not CraftingIsBusy() then
			if CursorHasItem() then
				ClearCursor()
			end
			if CraftingClearSlots then
				CraftingClearSlots(1)
			end
		end
		return
	end

	if code == 255 then
		EndAutomation("Timeout: the server did not respond.", false)
		return
	end

	-- 9 = invalid item. Treat the leftovers as rejected and continue with other items.
	if code ~= 0 and code ~= 9 then
		if code == 7 then
			-- busy: retry on the next tick
			state = "scrap"
			return
		end
		EndAutomation("Scrap error (code " .. code .. ").", false)
		return
	end

	totalScrapped = totalScrapped + ToNumber(scrapped)

	-- Anything still in a slot was refused by the server. Skip it for this run.
	for slot = 1, SCRAP_SLOTS do
		local entry = CraftingGetScrapItem(slot)
		if entry then
			local itemID = NormalizeEntry(entry)
			if itemID then
				blacklist[itemID] = true
			end
		end
	end

	local rejectedCount = ToNumber(rejected)
	if rejectedCount > 0 then
		Msg(rejectedCount .. " item(s) could not be scrapped and will be skipped.")
	end

	slotsUsed = 0
	state = "clearing"
	stateText = "Clearing slots ..."
	if CraftingIsOpen() and not CraftingIsBusy() then
		CraftingClearSlots(1)
	end
	UpdateStatus()
end

local function OnCraftingError(code)
	if not running then
		return
	end
	code = tonumber(code) or -1
	if code == 1 then
		state = "scrap"
	elseif code == 4 then
		if CursorHasItem() then
			ClearCursor()
		end
	elseif code == 5 or code == 6 then
		-- locked or busy: simply retry on the next tick
	else
		-- not fatal for the overall run
	end
end

---------------------------------------------------------------------------
-- User interface
---------------------------------------------------------------------------

function UpdateStatus()
	if not statusText then
		return
	end

	if not IS_HOT then
		statusText:SetText("This addon requires the HoT client.")
		if startButton then startButton:Disable() end
		if stopButton then stopButton:Disable() end
		return
	end

	if running then
		statusText:SetText(stateText ~= "" and stateText or "Running ...")
		if startButton then startButton:Disable() end
		if stopButton then stopButton:Enable() end
		return
	end

	if startButton then startButton:Enable() end
	if stopButton then stopButton:Disable() end

	if not CraftingIsOpen() then
		statusText:SetText("Ready. Open the forge and click Start.")
		return
	end

	local count = CountCandidates()
	if count == 0 then
		if not HasSelectedQuality() then
			statusText:SetText("Ready. Select qualities or Gems, or put Prismatic Repertoire / Rusted Relic in your bags.")
		else
			statusText:SetText("Ready. No matching items in your bags.")
		end
	else
		statusText:SetText("Ready. " .. count .. " matching item(s) in your bags.")
	end
end

function ShowWindow(force)
	if not frame then
		return
	end
	if force then
		windowSuppressed = false
	end
	frame:Show()
	UpdateStatus()
end

function HideWindow(suppress)
	if not frame then
		return
	end
	frame:Hide()
	if suppress then
		windowSuppressed = true
	end
end

local function CreateUI()
	if frame or not db then
		return
	end

	frame = CreateFrame("Frame", "HoTAutoScrapFrame", UIParent)
	frame:SetWidth(280)
	frame:SetHeight(372)
	frame:SetFrameStrata("FULLSCREEN_DIALOG")
	frame:SetToplevel(true)
	frame:SetClampedToScreen(true)
	frame:SetMovable(true)
	frame:EnableMouse(true)
	frame:RegisterForDrag("LeftButton")
	frame:SetBackdrop({
		bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
		edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
		tile = true,
		tileSize = 32,
		edgeSize = 32,
		insets = { left = 11, right = 12, top = 12, bottom = 11 },
	})
	frame:SetScript("OnDragStart", frame.StartMoving)
	frame:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		local point, _, relPoint, x, y = self:GetPoint()
		db.pos = { point = point, relPoint = relPoint, x = x, y = y }
	end)

	if db.pos then
		frame:SetPoint(db.pos.point, UIParent, db.pos.relPoint, db.pos.x, db.pos.y)
	else
		frame:SetPoint("TOPRIGHT", UIParent, "TOPRIGHT", -40, -140)
	end

	local title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
	title:SetPoint("TOP", 0, -16)
	title:SetText("HoT AutoScrap")

	local close = CreateFrame("Button", nil, frame, "UIPanelCloseButton")
	close:SetPoint("TOPRIGHT", -6, -6)
	close:SetScript("OnClick", function()
		HideWindow(true)
	end)

	local note = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	note:SetPoint("TOPLEFT", 18, -40)
	note:SetWidth(244)
	note:SetJustifyH("LEFT")
	note:SetText("Scraps weapons, armor and jewelry from your bags. Tick Gems to include gems. Prismatic Repertoire and Rusted Relic are always scrapped. Bank and equipped items are left untouched.")

	local y = -104
	for quality = QUALITY_MIN, QUALITY_MAX do
		local cb = CreateFrame("CheckButton", "HoTAutoScrapQ" .. quality, frame, "OptionsCheckButtonTemplate")
		cb:SetPoint("TOPLEFT", 20, y)
		cb:SetWidth(24)
		cb:SetHeight(24)
		cb:SetChecked(db.qualities[quality] and true or false)

		local text = _G[cb:GetName() .. "Text"]
		if text then
			text:SetText(QualityName(quality))
			text:SetTextColor(QualityColor(quality))
			text:SetWidth(180)
		end

		cb:SetScript("OnClick", function(self)
			db.qualities[quality] = self:GetChecked() and true or false
			UpdateStatus()
		end)

		-- Make the whole row clickable, not only the small check box.
		local hit = CreateFrame("Button", nil, frame)
		hit:SetPoint("LEFT", cb, "LEFT", 0, 0)
		hit:SetPoint("RIGHT", frame, "RIGHT", -22, 0)
		hit:SetHeight(24)
		hit:SetScript("OnClick", function()
			cb:SetChecked(not cb:GetChecked())
			db.qualities[quality] = cb:GetChecked() and true or false
			UpdateStatus()
		end)

		y = y - 24
	end

	-- HoT: gems have no equipment slot, so they get their own switch.
	local gemsCb = CreateFrame("CheckButton", "HoTAutoScrapGems", frame, "OptionsCheckButtonTemplate")
	gemsCb:SetPoint("TOPLEFT", 20, y)
	gemsCb:SetWidth(24)
	gemsCb:SetHeight(24)
	gemsCb:SetChecked(db.gems and true or false)

	local gemsText = _G[gemsCb:GetName() .. "Text"]
	if gemsText then
		gemsText:SetText("Gems")
		gemsText:SetWidth(180)
	end

	gemsCb:SetScript("OnClick", function(self)
		db.gems = self:GetChecked() and true or false
		UpdateStatus()
	end)

	local gemsHit = CreateFrame("Button", nil, frame)
	gemsHit:SetPoint("LEFT", gemsCb, "LEFT", 0, 0)
	gemsHit:SetPoint("RIGHT", frame, "RIGHT", -22, 0)
	gemsHit:SetHeight(24)
	gemsHit:SetScript("OnClick", function()
		gemsCb:SetChecked(not gemsCb:GetChecked())
		db.gems = gemsCb:GetChecked() and true or false
		UpdateStatus()
	end)

	y = y - 24

	statusText = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	statusText:SetPoint("TOPLEFT", 18, y - 6)
	statusText:SetWidth(244)
	statusText:SetJustifyH("LEFT")
	statusText:SetText("Ready.")

	startButton = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
	startButton:SetSize(104, 22)
	startButton:SetPoint("BOTTOMLEFT", 18, 16)
	startButton:SetText("Start")
	startButton:SetScript("OnClick", function()
		StartAutomation()
	end)

	stopButton = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
	stopButton:SetSize(104, 22)
	stopButton:SetPoint("BOTTOMRIGHT", -18, 16)
	stopButton:SetText("Stop")
	stopButton:SetScript("OnClick", function()
		EndAutomation("Stopped manually.", false)
	end)

	frame:Hide()
	UpdateStatus()
end

---------------------------------------------------------------------------
-- Auto-show the window when the forge opens (craft and scrap mode)
---------------------------------------------------------------------------

monitor:SetScript("OnUpdate", function(_, elapsed)
	monitor.elapsed = (monitor.elapsed or 0) + elapsed
	if monitor.elapsed < MONITOR_INTERVAL then
		return
	end
	monitor.elapsed = 0

	if not IS_HOT or not frame then
		return
	end

	if not CraftingIsOpen() then
		windowSuppressed = false
		return
	end

	if not windowSuppressed and not frame:IsShown() then
		frame:Show()
	end

	if frame:IsShown() and not running then
		UpdateStatus()
	end
end)

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

eventFrame:SetScript("OnEvent", function(_, event, ...)
	if event == "ADDON_LOADED" then
		local name = ...
		if name == ADDON_NAME then
			InitDB()
			CreateUI()
		end
		return
	end

	if event == "PLAYER_LEAVING_WORLD" then
		running = false
		state = "idle"
		stateText = ""
		autoFrame:Hide()
		if frame then
			frame:Hide()
		end
		return
	end

	if event == "HOT_CRAFTING_OPEN" then
		windowSuppressed = false
		if running and CraftingGetMode() ~= 1 then
			CraftingSetMode(1)
		end
		return
	end

	if event == "HOT_CRAFTING_CLOSE" then
		windowSuppressed = false
		if running then
			EndAutomation("Forge closed.", false)
		end
		if frame then
			frame:Hide()
		end
		return
	end

	if event == "HOT_CRAFTING_SLOTS_UPDATE" then
		local group = ...
		if running and group == 1 then
			local count = (CraftingGetNumScrapItems and CraftingGetNumScrapItems()) or 0
			slotsUsed = math.max(slotsUsed, count)
		end
		return
	end

	if event == "HOT_CRAFTING_SCRAP_RESULT" then
		local code, scrapped, rejected = ...
		OnScrapResult(code, scrapped, rejected)
		return
	end

	if event == "HOT_CRAFTING_ERROR" then
		local code = ...
		OnCraftingError(code)
		return
	end
end)

eventFrame:RegisterEvent("ADDON_LOADED")
eventFrame:RegisterEvent("PLAYER_LEAVING_WORLD")
if IS_HOT then
	eventFrame:RegisterEvent("HOT_CRAFTING_OPEN")
	eventFrame:RegisterEvent("HOT_CRAFTING_CLOSE")
	eventFrame:RegisterEvent("HOT_CRAFTING_SLOTS_UPDATE")
	eventFrame:RegisterEvent("HOT_CRAFTING_SCRAP_RESULT")
	eventFrame:RegisterEvent("HOT_CRAFTING_ERROR")
end

---------------------------------------------------------------------------
-- Slash command
---------------------------------------------------------------------------

SLASH_HOTAUTOSCRAP1 = "/autoscrap"
SlashCmdList["HOTAUTOSCRAP"] = function(message)
	message = string.lower(message or "")
	if message == "start" then
		StartAutomation()
	elseif message == "stop" then
		EndAutomation("Stopped manually.", false)
	else
		ShowWindow(true)
	end
end
