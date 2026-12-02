local addonName, ns = ...

-- Saved variable (initialized on ADDON_LOADED)
local db

-- Counter frame pieces (created on ADDON_LOADED)
local uiFrame
local uiIcon
local uiText

-- Runtime state. Kept in one table so every closure in the file captures a
-- single top-level local (see the closure-capture rule in CLAUDE.md).
local state = {
    inDelve = false,
    playerGUID = nil,       -- cached at PLAYER_LOGIN
    lootWindowOpen = false, -- true between LOOT_READY/LOOT_OPENED and LOOT_CLOSED
    lastLootWindowTime = 0, -- GetTime() of the last loot-window event (incl. close)
    completedAt = nil,      -- GetTime() at SCENARIO_COMPLETED (end-of-run S2 blackout)
    lastDirectCountAt = 0,  -- GetTime() of the last loot/contact count (gates the tracker fallback)
    lastCurrencyCountAt = 0, -- GetTime() of the last tracker-based count (gates chunk messages)
    evalToken = 0,          -- latest-wins debounce token for delve re-evaluation
    pewContext = nil,       -- { initial, reload, at } from the last PLAYER_ENTERING_WORLD
}

-- Midnight secret-value shims: 12.x can hand addons "secret" payloads that
-- error on comparison/string ops. On clients without the API the shims make
-- every value accessible (pre-secret behavior).
local issecretvalue = issecretvalue or function() return false end
local canaccessvalue = canaccessvalue or function() return true end
local function CanAccess(v)
    return v ~= nil and canaccessvalue(v)
end

local DB_DEFAULTS = {
    pos = { point = "CENTER", relPoint = "CENTER", x = 0, y = 200 },
    locked = false,      -- true = click-through (no dragging, no tooltip)
    scale = 1,           -- frame scale multiplier, see /mcc scale (0.5 - 3)
    debug = false,       -- calibration logging, see /mcc debug
    countMode = "loot",  -- "loot" (loot window + chunk messages) | "currency" (tracker currency 3253)
    currentRun = nil,    -- { count, instanceMapID, seen = {guid=true}, startedAt }
}

-- GameObject IDs of Mislaid Curiosity containers. 455914 is the known TWW-era
-- ID; the Midnight models (bags, mushrooms, vases, ethereal boxes) may be
-- separate IDs. To extend: enable /mcc debug, loot a curiosity, read the
-- "loot source" chat line and add the objectID (6th hyphen-field of the
-- GameObject GUID) here. Unknown pickups also trip the missed-pickup warning.
local MISLAID_OBJECT_IDS = {
    [455914] = true, -- Mislaid Curiosity
}

-- Item IDs of "Chunk of Companion Experience" — what a curiosity walked over
-- with Dundun's Favor hands you (no loot window). Chunks auto-consume but
-- still pass through the loot pipeline, so CHAT_MSG_LOOT sees them. IDs that
-- do not exist on this client are harmless (they simply never match). To
-- extend: /mcc debug prints the itemID of everything you self-loot in a delve.
local CHUNK_ITEM_IDS = {
    [228071] = true, -- Chunk of Companion Experience (TWW)
    [228072] = true, -- TWW quality variant (presumed)
    [228073] = true, -- TWW quality variant
    [254757] = true, -- Chunk of Companion Experience (Midnight, live in 12.1)
}

-- Fallback for chunk variants not in the table above: the display name inside
-- the loot link is matched for this substring (covers "Chunk of Companion
-- Experience" in every quality plus "Modest Chunk of ..."). English clients
-- only — other locales rely on the ID table.
local CHUNK_NAME_SUBSTRING = "Companion Experience"

-- Hidden server tracker "EVERGREEN Delves - Tracker - Mislaid Curiosity -
-- Weekly Cap". Increments when curiosities are looted (weekly-capped, possibly
-- bountiful-only) — used as a debug cross-check, and as the counting source in
-- "currency" mode (/mcc currency) if loot-based detection ever breaks in a patch.
local CURIOSITY_TRACKER_CURRENCY = 3253

-- Delves difficultyID: 208 in the Difficulty table (TWW through 12.1.7).
-- DifficultyUtil.ID has no Delves key (checked 12.1.0-12.1.7), so the 208
-- fallback is what actually applies; the lookup only matters if Blizzard
-- ever adds the key.
local DELVE_DIFFICULTY_ID = (DifficultyUtil and DifficultyUtil.ID and DifficultyUtil.ID.Delves) or 208

-- Chunk chat messages that belong to a loot window (curiosity looted normally,
-- Sturdy Chests) must not be counted as contact pickups. Chat can lag the
-- window close by ~1s, hence a trailing gate on top of the open-window flag.
local LOOT_WINDOW_SUPPRESS_SECONDS = 2.5

-- Blackout for chunk messages right after the delve completes, in case the
-- end-of-run ceremony ever pushes chunk items windowlessly.
local COMPLETION_SUPPRESS_SECONDS = 5

-- One pickup can announce itself through two channels (chunk loot message AND
-- tracker currency tick) in either order. Whichever lands first counts; the
-- other is ignored if it arrives within this window.
local CROSS_SIGNAL_DEDUP_SECONDS = 3

-- Restoring a run after /reload or relog only applies when the PEW flags are
-- fresher than this. Anything older means a normal entry, which always resets.
local PEW_CONTEXT_SECONDS = 10

---------------------------------------------------------------------------
-- Utilities
---------------------------------------------------------------------------

local function Print(msg)
    print("|cffcc99ffMislaidCuriosityCounter|r: " .. msg)
end

local function DebugPrint(msg)
    if db and db.debug then
        print("|cffcc99ffMCC-debug|r: " .. msg)
    end
end

local function InitDB()
    if not MislaidCuriosityCounterDB then
        MislaidCuriosityCounterDB = {}
    end
    for k, v in pairs(DB_DEFAULTS) do
        if MislaidCuriosityCounterDB[k] == nil then
            if type(v) == "table" then
                local copy = {}
                for k2, v2 in pairs(v) do copy[k2] = v2 end
                MislaidCuriosityCounterDB[k] = copy
            else
                MislaidCuriosityCounterDB[k] = v
            end
        end
    end
    if type(MislaidCuriosityCounterDB.pos) ~= "table" then
        MislaidCuriosityCounterDB.pos = { point = "CENTER", relPoint = "CENTER", x = 0, y = 200 }
    end
    if MislaidCuriosityCounterDB.countMode ~= "loot" and MislaidCuriosityCounterDB.countMode ~= "currency" then
        MislaidCuriosityCounterDB.countMode = "loot"
    end
    local scale = tonumber(MislaidCuriosityCounterDB.scale)
    if not scale or scale < 0.5 or scale > 3 then
        MislaidCuriosityCounterDB.scale = 1
    end
    if type(MislaidCuriosityCounterDB.currentRun) == "table" then
        local run = MislaidCuriosityCounterDB.currentRun
        run.count = tonumber(run.count) or 0
        if type(run.seen) ~= "table" then run.seen = {} end
    end
    db = MislaidCuriosityCounterDB
end

local function GetPlayerGUID()
    if not state.playerGUID then
        state.playerGUID = UnitGUID("player")
    end
    return state.playerGUID
end

---------------------------------------------------------------------------
-- Delve Detection
---------------------------------------------------------------------------

-- Detector proven in Plumber (API.lua ~4351): C_PartyInfo.IsPartyWalkIn().
-- C_DelvesUI.HasActiveDelve was rejected there (fails on relog inside a
-- delve). IsPartyWalkIn() quirks: (a) also true in follower dungeons, so the
-- instanceType == "scenario" gate is mandatory; (b) still true momentarily
-- AFTER leaving a delve, so transitions are only evaluated on a delay.
-- difficultyID is checked first: it is authoritative when present, and makes
-- detection independent of the walk-in API on relog edge cases.

-- Tales (new in 12.1.7) run on the delve framework: tiered entrance and the
-- delve difficulty picker. The scenario maps added in 12.1.7 use difficulty
-- 12 ("Normal Scenario"), not 208, so only the walk-in fallback could take a
-- Tale for a delve. Blizzard's scenario tracker tells the two apart with
-- C_DelvesUI.HasActiveTale(); nil when the API is missing.
local function IsInTale()
    return C_DelvesUI and C_DelvesUI.HasActiveTale and C_DelvesUI.HasActiveTale() == true
end

local function GetDelveStatus()
    local _, instanceType, difficultyID, _, _, _, _, instanceMapID = GetInstanceInfo()
    if instanceType ~= "scenario" then
        return false, instanceMapID
    end
    if difficultyID == DELVE_DIFFICULTY_ID then
        return true, instanceMapID
    end
    -- After the 208 check on purpose: a real delve has already returned, so
    -- the Tale guard can only ever reject a non-208 walk-in scenario.
    if IsInTale() then
        return false, instanceMapID
    end
    local walkIn = C_PartyInfo and C_PartyInfo.IsPartyWalkIn and C_PartyInfo.IsPartyWalkIn()
    return walkIn == true, instanceMapID
end

---------------------------------------------------------------------------
-- Counter Frame
---------------------------------------------------------------------------

local function UpdateDisplay()
    if not uiFrame then return end
    local count = (db.currentRun and db.currentRun.count) or 0
    uiText:SetText(count)
end

local function ApplyPosition()
    if not uiFrame then return end
    local pos = db.pos
    uiFrame:ClearAllPoints()
    uiFrame:SetPoint(pos.point or "CENTER", UIParent, pos.relPoint or "CENTER", pos.x or 0, pos.y or 0)
end

local function SavePosition()
    local point, _, relPoint, x, y = uiFrame:GetPoint(1)
    db.pos = {
        point = point,
        relPoint = relPoint,
        x = math.floor((x or 0) + 0.5),
        y = math.floor((y or 0) + 0.5),
    }
end

local function ApplyLock()
    -- Locked = click-through: no dragging, no tooltip, no mouse blocking.
    uiFrame:EnableMouse(not db.locked)
end

local function ApplyScale()
    -- Multiplies with the global UI scale; on heavily scaled-down UIs bump
    -- this up via /mcc scale. Changing it can shift the frame slightly
    -- (anchor offsets are in scaled units) — just drag it back.
    uiFrame:SetScale(db.scale or 1)
end

local function CreateUI()
    uiFrame = CreateFrame("Frame", "MislaidCuriosityCounterFrame", UIParent)
    uiFrame:SetSize(64, 30)
    uiFrame:SetFrameStrata("MEDIUM")
    uiFrame:SetClampedToScreen(true)
    uiFrame:SetMovable(true)
    -- Position is owned by our SavedVariables; keep layout-local.txt out of it.
    if uiFrame.SetDontSavePosition then
        uiFrame:SetDontSavePosition(true)
    end
    uiFrame:RegisterForDrag("LeftButton")
    uiFrame:Hide()

    uiIcon = uiFrame:CreateTexture(nil, "ARTWORK")
    uiIcon:SetSize(20, 20)
    uiIcon:SetPoint("LEFT", 4, 0)
    local icon = C_Item and C_Item.GetItemIconByID and C_Item.GetItemIconByID(228071)
    uiIcon:SetTexture(icon or "Interface\\Icons\\INV_Misc_Bag_10")

    uiText = uiFrame:CreateFontString(nil, "ARTWORK", "GameFontHighlightLarge")
    uiText:SetPoint("LEFT", uiIcon, "RIGHT", 6, 0)
    uiText:SetText("0")

    uiFrame:SetScript("OnDragStart", function(self)
        if not db.locked then
            self:StartMoving()
        end
    end)
    uiFrame:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        self:SetUserPlaced(false)
        SavePosition()
        ApplyPosition()
    end)
    uiFrame:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText("Mislaid Curiosity Counter")
        local count = (db.currentRun and db.currentRun.count) or 0
        GameTooltip:AddLine("Curiosities this run: " .. count, 1, 1, 1)
        GameTooltip:AddLine("Drag to move — /mcc lock to lock in place.", 0.7, 0.7, 0.7)
        GameTooltip:Show()
    end)
    uiFrame:SetScript("OnLeave", function()
        GameTooltip:Hide()
    end)

    ApplyScale()
    ApplyPosition()
    ApplyLock()
    UpdateDisplay()
end

---------------------------------------------------------------------------
-- Run Lifecycle
---------------------------------------------------------------------------

local function OnDelveEntered(instanceMapID)
    -- Restore only when this "entry" is really a /reload or relog inside the
    -- same delve (fresh PEW with the matching flag). Every real entry resets,
    -- including stepping out of the entrance and walking straight back in.
    local ctx = state.pewContext
    local fromSavedSession = ctx and (ctx.initial or ctx.reload)
        and (GetTime() - ctx.at) < PEW_CONTEXT_SECONDS
    local run = db.currentRun
    if fromSavedSession and run and run.instanceMapID == instanceMapID then
        DebugPrint("restored run (count " .. run.count .. ") after reload/relog")
    else
        db.currentRun = {
            count = 0,
            instanceMapID = instanceMapID,
            seen = {},
            startedAt = time(),
        }
        DebugPrint("new run started (instanceMapID " .. tostring(instanceMapID) .. ")")
    end
    state.completedAt = nil
    uiFrame:Show()
    UpdateDisplay()
end

local function OnDelveLeft()
    state.lootWindowOpen = false
    uiFrame:Hide()
    DebugPrint("left delve")
end

-- Idempotent: diffs the detector against state.inDelve and only dispatches on
-- transitions, so the layered re-checks below can call it as often as needed.
local function EvaluateDelveState()
    local inDelve, instanceMapID = GetDelveStatus()
    if inDelve and not state.inDelve then
        state.inDelve = true
        OnDelveEntered(instanceMapID)
    elseif not inDelve and state.inDelve then
        state.inDelve = false
        OnDelveLeft()
    end
end

-- Latest-wins debounce for bursty events (PLAYER_MAP_CHANGED,
-- WALK_IN_DATA_UPDATE): a storm collapses into one evaluation `delay` seconds
-- after the last event. The delay also covers IsPartyWalkIn() still being
-- true right after leaving a delve. PEW re-checks bypass the token on purpose
-- so a late burst cannot cancel them.
local function ScheduleEvaluate(delay)
    state.evalToken = state.evalToken + 1
    local token = state.evalToken
    C_Timer.After(delay, function()
        if token == state.evalToken then
            EvaluateDelveState()
        end
    end)
end

---------------------------------------------------------------------------
-- Counting Pipeline
---------------------------------------------------------------------------

-- Single sink for all three signal sources. Modes are mutually exclusive:
-- "loot" accepts loot-window and contact pickups, "currency" accepts only the
-- tracker currency — so no cross-source dedup is ever needed.
local function AddCuriosity(source, key, amount)
    if not state.inDelve or not db.currentRun then return end
    local mode = db.countMode
    if mode == "loot" and source == "currency" then return end
    if mode == "currency" and source ~= "currency" then
        DebugPrint("ignored " .. source .. " pickup (currency mode): " .. tostring(key))
        return
    end
    db.currentRun.count = db.currentRun.count + (amount or 1)
    if source == "currency" or source == "currency-fallback" then
        state.lastCurrencyCountAt = GetTime()
    else
        state.lastDirectCountAt = GetTime()
    end
    UpdateDisplay()
    DebugPrint("counted #" .. db.currentRun.count .. " via " .. source .. " (" .. tostring(key) .. ")")
end

-- GUID layout: GameObject-0-serverID-instanceID-zoneUID-objectID-spawnUID.
-- Creature/Vehicle GUIDs share the shape, so the type-prefix check is
-- mandatory — otherwise npcIDs would get matched against the object table.
local function GetGameObjectID(guid)
    local kind, _, _, _, _, objectID = strsplit("-", guid)
    if kind == "GameObject" then
        return tonumber(objectID)
    end
end

-- S1: manual loot. Runs on BOTH LOOT_READY and LOOT_OPENED — READY can
-- double-fire and fast-loot addons can clear slots before OPENED; scanning
-- both with the per-run seen-GUID set makes the ordering irrelevant. The set
-- lives in SavedVariables so a reopened, half-looted curiosity cannot
-- double-count even across a /reload.
local function ScanLootWindow()
    if not state.inDelve or not db.currentRun then return end
    for slot = 1, GetNumLootItems() do
        -- GetLootSourceInfo returns alternating <guid, quantity> pairs
        -- (multiple pairs when AoE loot merges several sources into a slot).
        local sources = { GetLootSourceInfo(slot) }
        for i = 1, #sources, 2 do
            local guid = sources[i]
            if CanAccess(guid) and type(guid) == "string" then
                DebugPrint("loot source: " .. guid)
                local objectID = GetGameObjectID(guid)
                if objectID and MISLAID_OBJECT_IDS[objectID] and not db.currentRun.seen[guid] then
                    db.currentRun.seen[guid] = true
                    AddCuriosity("loot", guid)
                end
            end
        end
    end
end

-- S2: Dundun's Favor contact pickups. A consumed curiosity hands the player a
-- Chunk of Companion Experience with no loot window; the chunk still shows up
-- as a self CHAT_MSG_LOOT line. Chunks that came OUT of a loot window
-- (curiosity counted by S1, Sturdy Chests) are suppressed via the open-window
-- flag plus a trailing time gate. Deliberately NO dedup between S2 counts:
-- every qualifying message is one pickup, so two walk-overs in quick
-- succession both count.
-- Retail arg layout (see Plumber LootUI_Display.lua): text(1), ...,
-- lineID(11), senderGUID(12).
local function OnChatMsgLoot(text, ...)
    if not state.inDelve then return end
    local senderGUID = select(11, ...)
    if not (CanAccess(text) and CanAccess(senderGUID)) then return end
    if senderGUID ~= GetPlayerGUID() then return end
    local itemID = tonumber(string.match(text, "item:(%d+)"))
    if not itemID then return end
    local linkName = string.match(text, "%[(.-)%]")
    -- ID table first; the name fallback catches quality/patch variants that
    -- are not in the table yet (English clients).
    local isChunk = CHUNK_ITEM_IDS[itemID]
        or (linkName and string.find(linkName, CHUNK_NAME_SUBSTRING, 1, true) ~= nil)
    if not isChunk then
        -- Calibration aid: discover new chunk itemIDs from here.
        DebugPrint("self loot: item " .. itemID .. (linkName and (" [" .. linkName .. "]") or ""))
        return
    end
    -- Trust the open-window flag only while loot events keep it fresh: if a
    -- LOOT_CLOSED ever went missing, a stale flag must not suppress contact
    -- counting for the rest of the run. Long-open windows stay covered anyway
    -- because LOOT_SLOT_CLEARED re-stamps the timestamp on every looted slot.
    local sinceWindow = GetTime() - state.lastLootWindowTime
    if (state.lootWindowOpen and sinceWindow < 15) or sinceWindow < LOOT_WINDOW_SUPPRESS_SECONDS then
        DebugPrint("chunk " .. itemID .. " suppressed (loot window)")
        return
    end
    if state.completedAt and (GetTime() - state.completedAt) < COMPLETION_SUPPRESS_SECONDS then
        DebugPrint("chunk " .. itemID .. " suppressed (completion ceremony)")
        return
    end
    if (GetTime() - state.lastCurrencyCountAt) < CROSS_SIGNAL_DEDUP_SECONDS then
        DebugPrint("chunk " .. itemID .. " suppressed (already counted via tracker)")
        return
    end
    AddCuriosity("contact", itemID)
end

-- S3: hidden tracker currency. In the default loot mode it is a self-healing
-- FALLBACK: when the server counted a curiosity but no loot window or chunk
-- message matched within the dedup window (unknown object/item ID, or the
-- pickup produced no client loot event at all), the tick itself is counted.
-- In currency mode it is the only counting source.
local function OnCurrencyUpdate(currencyID, quantity, quantityChange)
    if not state.inDelve then return end
    if not (CanAccess(currencyID) and CanAccess(quantityChange)) then return end
    if type(quantityChange) ~= "number" then return end
    if currencyID ~= CURIOSITY_TRACKER_CURRENCY then
        -- Calibration aid: reveals whether Midnight moved the tracker to a
        -- different currency ID (or grants companion XP as a currency).
        if quantityChange ~= 0 then
            DebugPrint("currency " .. tostring(currencyID) .. " change " .. quantityChange
                .. " (total " .. tostring(quantity) .. ")")
        end
        return
    end
    if quantityChange <= 0 then return end
    DebugPrint("tracker currency +" .. quantityChange .. " (total " .. tostring(quantity) .. ")")
    if db.countMode == "currency" then
        AddCuriosity("currency", currencyID, quantityChange)
    elseif (GetTime() - state.lastDirectCountAt) >= CROSS_SIGNAL_DEDUP_SECONDS then
        AddCuriosity("currency-fallback", currencyID, quantityChange)
        DebugPrint("no loot/contact signal preceded this tick — counted via tracker fallback (unknown item/object ID? check the lines above)")
    else
        DebugPrint("tracker tick matches a pickup already counted")
    end
end

---------------------------------------------------------------------------
-- Slash Commands
---------------------------------------------------------------------------

local function ShowStatus()
    local inDelve = state.inDelve
    local name, instanceType, difficultyID, _, _, _, _, instanceMapID = GetInstanceInfo()
    local walkIn = C_PartyInfo and C_PartyInfo.IsPartyWalkIn and C_PartyInfo.IsPartyWalkIn()
    local count = (db.currentRun and db.currentRun.count) or 0

    print("|cffcc99ffMislaidCuriosityCounter|r status:")
    print("  In delve: " .. (inDelve and "|cff00ff00yes|r" or "|cff888888no|r")
        .. (inDelve and ("  —  curiosities this run: |cff00ff00" .. count .. "|r") or ""))
    print("  Instance: " .. tostring(name) .. " (type " .. tostring(instanceType)
        .. ", difficultyID " .. tostring(difficultyID)
        .. ", instanceMapID " .. tostring(instanceMapID)
        .. ", IsPartyWalkIn " .. tostring(walkIn)
        .. ", HasActiveTale " .. tostring(IsInTale()) .. ")")
    print("  Mode: |cffffff00" .. db.countMode .. "|r"
        .. "   Scale: |cffffff00" .. (db.scale or 1) .. "|r"
        .. "   Debug: " .. (db.debug and "|cff00ff00on|r" or "|cff888888off|r")
        .. "   Frame: " .. (db.locked and "|cffffff00locked|r" or "|cff00ff00unlocked|r"))
end

local function PrintUsage()
    print("|cffcc99ffMislaidCuriosityCounter|r usage:")
    print("  |cffffff00/mcc|r — show status and detection diagnostic")
    print("  |cffffff00/mcc reset|r — reset the counter for this run")
    print("  |cffffff00/mcc debug|r — toggle calibration logging (loot sources, itemIDs, tracker currency)")
    print("  |cffffff00/mcc lock|r / |cffffff00unlock|r — lock (click-through) / unlock the frame")
    print("  |cffffff00/mcc scale <0.5-3>|r — resize the counter (e.g. /mcc scale 1.5)")
    print("  |cffffff00/mcc resetpos|r — move the frame back to its default position")
    print("  |cffffff00/mcc currency|r — toggle counting via the hidden tracker currency (experimental)")
end

local function RegisterSlashCommands()
    SLASH_MISLAIDCURIOSITYCOUNTER1 = "/mcc"
    SLASH_MISLAIDCURIOSITYCOUNTER2 = "/mislaidcuriositycounter"
    SlashCmdList["MISLAIDCURIOSITYCOUNTER"] = function(msg)
        local cmd, rest = strtrim(msg or ""):match("^(%S*)%s*(.*)$")
        cmd = (cmd or ""):lower()
        if cmd == "" then
            ShowStatus()
            PrintUsage()
        elseif cmd == "scale" then
            local value = tonumber(rest)
            if not value then
                Print("Current scale: |cffffff00" .. (db.scale or 1) .. "|r — usage: /mcc scale 0.5-3 (e.g. /mcc scale 1.5).")
            else
                if value < 0.5 then value = 0.5 elseif value > 3 then value = 3 end
                db.scale = value
                ApplyScale()
                Print("Counter scale set to |cffffff00" .. db.scale .. "|r.")
            end
        elseif cmd == "reset" then
            if state.inDelve and db.currentRun then
                db.currentRun.count = 0
                db.currentRun.seen = {}
                UpdateDisplay()
                Print("Counter reset.")
            else
                db.currentRun = nil
                Print("Stored run cleared.")
            end
        elseif cmd == "debug" then
            db.debug = not db.debug
            Print("Debug/calibration mode " .. (db.debug and "|cff00ff00on|r — loot sources, self-loot itemIDs and tracker-currency changes in delves will be printed." or "|cff888888off|r."))
        elseif cmd == "lock" then
            db.locked = true
            ApplyLock()
            Print("Frame locked (click-through).")
        elseif cmd == "unlock" then
            db.locked = false
            ApplyLock()
            Print("Frame unlocked — drag it to move.")
        elseif cmd == "resetpos" then
            db.pos = { point = "CENTER", relPoint = "CENTER", x = 0, y = 200 }
            ApplyPosition()
            Print("Frame position reset.")
        elseif cmd == "currency" then
            if db.countMode == "currency" then
                db.countMode = "loot"
                Print("Counting via loot detection (default).")
            else
                db.countMode = "currency"
                Print("Counting via the hidden tracker currency. |cffff6600Experimental|r: the tracker is weekly-capped and may only tick in bountiful delves — switch back with /mcc currency if counts stop.")
            end
        else
            PrintUsage()
        end
    end
end

---------------------------------------------------------------------------
-- Event Handling
---------------------------------------------------------------------------

local frame = CreateFrame("Frame")

local function RegisterGameEvents(self)
    self:RegisterEvent("PLAYER_LOGIN")
    self:RegisterEvent("PLAYER_ENTERING_WORLD")
    self:RegisterEvent("PLAYER_MAP_CHANGED")
    self:RegisterEvent("LOOT_READY")
    self:RegisterEvent("LOOT_OPENED")
    self:RegisterEvent("LOOT_SLOT_CLEARED")
    self:RegisterEvent("LOOT_CLOSED")
    self:RegisterEvent("CHAT_MSG_LOOT")
    self:RegisterEvent("CURRENCY_DISPLAY_UPDATE")
    -- Debug-only taps: cheap no-ops unless /mcc debug is on inside a delve.
    self:RegisterEvent("CHAT_MSG_CURRENCY")
    self:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
    -- Newer events, gated so a future client rename cannot error the addon.
    local isValid = C_EventUtils and C_EventUtils.IsEventValid
    if not isValid or C_EventUtils.IsEventValid("WALK_IN_DATA_UPDATE") then
        pcall(self.RegisterEvent, self, "WALK_IN_DATA_UPDATE")
    end
    if not isValid or C_EventUtils.IsEventValid("SCENARIO_COMPLETED") then
        pcall(self.RegisterEvent, self, "SCENARIO_COMPLETED")
    end
end

frame:SetScript("OnEvent", function(self, event, ...)
    if event == "ADDON_LOADED" then
        local loaded = ...
        if loaded == addonName then
            InitDB()
            CreateUI()
            self:UnregisterEvent("ADDON_LOADED")
            RegisterGameEvents(self)
        end
    elseif event == "PLAYER_LOGIN" then
        state.playerGUID = UnitGUID("player")
        RegisterSlashCommands()
    elseif event == "PLAYER_ENTERING_WORLD" then
        local isInitialLogin, isReloadingUi = ...
        state.pewContext = { initial = isInitialLogin, reload = isReloadingUi, at = GetTime() }
        EvaluateDelveState()
        -- Map/walk-in data can lag the loading screen; direct re-checks
        -- (bypassing the burst-debounce token) make sure a transition lands.
        C_Timer.After(0.5, EvaluateDelveState)
        C_Timer.After(1, EvaluateDelveState)
        C_Timer.After(3, EvaluateDelveState)
    elseif event == "PLAYER_MAP_CHANGED" or event == "WALK_IN_DATA_UPDATE" then
        ScheduleEvaluate(0.5)
    elseif event == "LOOT_READY" or event == "LOOT_OPENED" then
        state.lootWindowOpen = true
        state.lastLootWindowTime = GetTime()
        ScanLootWindow()
    elseif event == "LOOT_SLOT_CLEARED" then
        -- Looting a slot re-stamps window activity so chunks taken out of a
        -- long-open window still land inside the suppression tail.
        state.lastLootWindowTime = GetTime()
    elseif event == "LOOT_CLOSED" then
        -- Fires twice in a row on retail; both are harmless here.
        state.lootWindowOpen = false
        state.lastLootWindowTime = GetTime()
    elseif event == "CHAT_MSG_LOOT" then
        OnChatMsgLoot(...)
    elseif event == "CURRENCY_DISPLAY_UPDATE" then
        OnCurrencyUpdate(...)
    elseif event == "CHAT_MSG_CURRENCY" then
        -- Calibration: reveals grants delivered as currency instead of items.
        if state.inDelve and db.debug then
            local text = ...
            if CanAccess(text) then
                DebugPrint("currency msg: " .. tostring(text))
            end
        end
    elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
        -- Calibration: reveals a countable pickup spell, if one exists. Noisy
        -- in combat — toggle debug right before walking over a curiosity.
        if state.inDelve and db.debug then
            local _, _, spellID = ...
            if CanAccess(spellID) then
                DebugPrint("player cast: " .. tostring(spellID))
            end
        end
    elseif event == "SCENARIO_COMPLETED" then
        if state.inDelve then
            state.completedAt = GetTime()
            DebugPrint("scenario completed — contact counting paused for " .. COMPLETION_SUPPRESS_SECONDS .. "s")
        end
    end
end)

frame:RegisterEvent("ADDON_LOADED")
