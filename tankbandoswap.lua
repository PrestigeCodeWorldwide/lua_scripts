---@type Mq
local mq = require("mq")
---@type BL
local BL = require("biggerlib")
local imgui = require("ImGui")
local bit = require("bit")

BL.info("TankBandoSwap Script v1.30 Started")

-- Get command-line argument
local arg = ...
local argThreshold = tonumber(arg)
local threshold = argThreshold or 3
local swapOnNamed = false
local skEpic = true

local currentSet = "Unknown"
local thresholdInput = threshold
local showSettingsWindow = false

-- Bandolier sets are read from the character TLO rather than hard-coded.
-- thresholdSet is used at/above the threshold (or on named targets);
-- belowThresholdSet is used the rest of the time.
local thresholdSet = "Shield"
local belowThresholdSet = (mq.TLO.Me.Class.ShortName() == "WAR") and "DW" or "2H"

-- Settings persist per character, since bandolier sets are character-specific.
local configPath = ("%s/TankBandoSwap_%s_%s.lua"):format(
    mq.configDir,
    mq.TLO.EverQuest.Server() or "Unknown",
    mq.TLO.Me.DisplayName() or mq.TLO.Me.Name() or "Unknown")

local function saveSettings()
    mq.pickle(configPath, {
        threshold = threshold,
        swapOnNamed = swapOnNamed,
        skEpic = skEpic,
        thresholdSet = thresholdSet,
        belowThresholdSet = belowThresholdSet,
    })
end

local function loadSettings()
    local chunk = loadfile(configPath)
    if not chunk then return false end

    local ok, saved = pcall(chunk)
    if not ok or type(saved) ~= 'table' then return false end

    if type(saved.threshold) == 'number' and saved.threshold > 0 then
        threshold = math.floor(saved.threshold)
        thresholdInput = threshold
    end
    if type(saved.swapOnNamed) == 'boolean' then swapOnNamed = saved.swapOnNamed end
    if type(saved.skEpic) == 'boolean' then skEpic = saved.skEpic end
    if type(saved.thresholdSet) == 'string' and saved.thresholdSet ~= '' then
        thresholdSet = saved.thresholdSet
    end
    if type(saved.belowThresholdSet) == 'string' and saved.belowThresholdSet ~= '' then
        belowThresholdSet = saved.belowThresholdSet
    end
    return true
end

local loadedSettings = loadSettings()
-- An explicit command-line threshold always wins over the saved value.
if argThreshold then
    threshold = argThreshold
    thresholdInput = threshold
end
if loadedSettings then
    BL.info("Loaded TankBandoSwap settings from " .. configPath)
end
BL.info(string.format("TankBandoSwap using XTarget threshold: %d, Swap on named: %s, SK Epic: %s, >= set: %s, <= set: %s",
    threshold, tostring(swapOnNamed), tostring(skEpic), tostring(thresholdSet), tostring(belowThresholdSet)))

local BANDOLIER_CACHE_MS = 2000
local bandolierCache = { time = -BANDOLIER_CACHE_MS, names = {} }

local function getBandolierNames()
    local now = mq.gettime()
    if (now - bandolierCache.time) < BANDOLIER_CACHE_MS then
        return bandolierCache.names
    end

    local names = {}
    for i = 1, 20 do
        local ok, name = pcall(function()
            return mq.TLO.Me.Bandolier(i).Name()
        end)
        if ok and type(name) == 'string' and name ~= '' then
            names[#names + 1] = name
        end
    end

    bandolierCache.names = names
    bandolierCache.time = now
    return names
end

-- Prefer an exact (case-insensitive) match, then a name containing the
-- preferred fragment (e.g. "shield", "dw", "2h"), then the first set.
local function resolveSetName(names, current, preferredFragment)
    if type(current) == 'string' and current ~= '' then
        for _, name in ipairs(names) do
            if name:lower() == current:lower() then
                return name
            end
        end
    end
    if preferredFragment then
        for _, name in ipairs(names) do
            if name:lower():find(preferredFragment, 1, true) then
                return name
            end
        end
    end
    return names[1]
end

local function refreshBandolierSelections()
    local names = getBandolierNames()
    if #names == 0 then return names end

    thresholdSet = resolveSetName(names, thresholdSet, "shield")
    local preferredBelow = (mq.TLO.Me.Class.ShortName() == "WAR") and "dw" or "2h"
    belowThresholdSet = resolveSetName(names, belowThresholdSet, preferredBelow)
    return names
end

refreshBandolierSelections()

-- Returns whether Lich Sting Recourse is up and its remaining time in seconds.
local function getLichStingInfo()
    local function read(getter)
        local ok, active, remaining = pcall(function()
            local entry = getter()
            if not entry or not entry() then return false, 0 end
            local duration = entry.Duration
            return true, duration and duration.TotalSeconds() or 0
        end)
        if ok then return active, remaining end
        return false, 0
    end

    -- Short-duration buffs live in the Song window, not the main Buff window.
    local active, remaining = read(function() return mq.TLO.Me.Song("Lich Sting Recourse") end)
    if active then return true, remaining end

    -- Still check the main buff window in case it gets stored there.
    return read(function() return mq.TLO.Me.Buff("Lich Sting Recourse") end)
end

local function hasLichStingRecourse()
    return (getLichStingInfo())
end

local function formatRemaining(seconds)
    seconds = math.max(0, math.floor(seconds or 0))
    local minutes = math.floor(seconds / 60)
    seconds = seconds % 60
    if minutes > 0 then
        return string.format("%d:%02d", minutes, seconds)
    end
    return string.format("%ds", seconds)
end

-- ImGui UI
mq.imgui.init("TankBandoSwapUI", function()
    -- Begin window and check if it's open
    local windowOpen = imgui.Begin("Tank Bando Swap", true)
    if not windowOpen then
        imgui.End()
        mq.exit() -- Exit the script when X is clicked
        return
    end

    -- Keep saved/loaded set names valid even while settings are closed.
    refreshBandolierSelections()

    -- Gear button opens the settings window.
    imgui.PushStyleColor(ImGuiCol.Button, 0, 0, 0, 0) -- Transparent background
    imgui.PushStyleColor(ImGuiCol.ButtonHovered, 0.1, 0.1, 0.1, 0.5) -- Slight hover
    imgui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold like HunterHood gear
    if imgui.Button('\xef\x80\x93##settings_gear') then
        showSettingsWindow = not showSettingsWindow
    end
    imgui.PopStyleColor(3)
    if imgui.IsItemHovered() then
        imgui.SetTooltip("Toggle Settings Window")
    end
    imgui.SameLine()
    imgui.Text("Current Set: " .. (currentSet or "Unknown"))

    imgui.Text("XTargets: " .. tostring(mq.TLO.Me.XTarget() or 0))
    imgui.Text("Target is Named: " .. (mq.TLO.Target.Named() and "Yes" or "No"))

    -- SK epic handling. Label is grey when disabled, white when enabled, and
    -- lime green while Lich Sting Recourse is active.
    local lichActive, lichRemaining = getLichStingInfo()
    if not skEpic then
        imgui.PushStyleColor(ImGuiCol.Text, 0.5, 0.5, 0.5, 1.0)
        imgui.PushStyleColor(ImGuiCol.CheckMark, 0.5, 0.5, 0.5, 1.0)
    elseif lichActive then
        imgui.PushStyleColor(ImGuiCol.Text, 0.0, 0.95, 0.0, 1.0)
        imgui.PushStyleColor(ImGuiCol.CheckMark, 0.0, 0.95, 0.0, 1.0)
    else
        imgui.PushStyleColor(ImGuiCol.Text, 1.0, 1.0, 1.0, 1.0)
        imgui.PushStyleColor(ImGuiCol.CheckMark, 1.0, 1.0, 1.0, 1.0)
    end
    local newSkEpic = imgui.Checkbox("SK Epic", skEpic)
    if imgui.IsItemHovered() then
        imgui.SetTooltip("While Lich Sting Recourse is active, skip threshold set swaps.\n" ..
            "Stay in the below threshold set instead.")
    end
    if newSkEpic ~= nil and newSkEpic ~= skEpic then
        skEpic = newSkEpic
        BL.info("SK Epic handling: " .. tostring(skEpic))
        saveSettings()
    end
    if lichActive then
        imgui.SameLine()
        imgui.Text(("(%s)"):format(formatRemaining(lichRemaining)))
    end
    imgui.PopStyleColor(2)

    -- Threshold input stays on the main window, directly below SK Epic.
    imgui.Text("Threshold:")
    imgui.SameLine()
    imgui.SetNextItemWidth(70)
    local newThreshold = imgui.InputInt("##threshold", thresholdInput)
    if newThreshold and newThreshold > 0 and newThreshold ~= threshold then
        threshold = newThreshold
        thresholdInput = newThreshold
        BL.info("Threshold updated to: " .. threshold)
        saveSettings()
    end

    -- Remember where the main window is so the settings window pops out beside it.
    local mainX, mainY = imgui.GetWindowPos()
    local mainW = imgui.GetWindowSize()

    imgui.End()

    -- Settings window, toggled by the gear button.
    if showSettingsWindow then
        imgui.SetNextWindowPos(mainX + mainW + 8, mainY, ImGuiCond.FirstUseEver)
        -- Keep the popout narrow; AlwaysAutoResize still fits the height.
        imgui.SetNextWindowSizeConstraints(110, 0, 140, 2000)

        local dummyOpen = true
        local settingsOpen = imgui.Begin("Tank Bando Swap Settings", dummyOpen,
            bit.bor(ImGuiWindowFlags.NoTitleBar, ImGuiWindowFlags.AlwaysAutoResize))
        if settingsOpen then
            -- Bandolier set pickers, populated from the character's saved sets.
            imgui.PushItemWidth(90)
            local bandolierNames = refreshBandolierSelections()
            if #bandolierNames == 0 then
                imgui.TextColored(0.65, 0.65, 0.65, 1.0, "No bandolier sets found")
            else
                local function indexOf(setName)
                    -- The MQ ImGui array helpers use 1-based indices.
                    for i, name in ipairs(bandolierNames) do
                        if name == setName then return i end
                    end
                    return 0
                end

                local newThresholdIdx = imgui.Combo((">= %d##thresholdSet"):format(threshold), indexOf(thresholdSet),
                    bandolierNames, #bandolierNames)
                if newThresholdIdx ~= nil then
                    local picked = bandolierNames[newThresholdIdx]
                    if picked and picked ~= thresholdSet then
                        thresholdSet = picked
                        BL.info("Threshold swap set: " .. thresholdSet)
                        saveSettings()
                    end
                end
                if imgui.IsItemHovered() then
                    imgui.SetTooltip("Set used at/above the XTarget threshold, or on named targets when enabled")
                end

                local newBelowIdx = imgui.Combo(("<= %d##belowThresholdSet"):format(threshold), indexOf(belowThresholdSet),
                    bandolierNames, #bandolierNames)
                if newBelowIdx ~= nil then
                    local picked = bandolierNames[newBelowIdx]
                    if picked and picked ~= belowThresholdSet then
                        belowThresholdSet = picked
                        BL.info("Below threshold swap set: " .. belowThresholdSet)
                        saveSettings()
                    end
                end
                if imgui.IsItemHovered() then
                    imgui.SetTooltip("Set used below the XTarget threshold (and off named targets)")
                end
            end
            imgui.PopItemWidth()

            -- Named target swapping
            local newSwapOnNamed = imgui.Checkbox("Swap on Named", swapOnNamed)
            if imgui.IsItemHovered() then
                imgui.SetTooltip("Will use the Threshold Set on named mobs when checked")
            end
            if newSwapOnNamed ~= nil and newSwapOnNamed ~= swapOnNamed then
                swapOnNamed = newSwapOnNamed
                BL.info("Swap on named target: " .. tostring(swapOnNamed))
                saveSettings()
            end
        end
        imgui.End()
    end
end)

-- Logic loop
while true do
    local me = mq.TLO.Me
    local target = mq.TLO.Target
    local xtarCount = me.XTarget()
    -- With SK Epic enabled and Lich Sting Recourse up, ignore threshold set
    -- swaps and stay in the below threshold set.
    local epicOverride = skEpic and hasLichStingRecourse()
    local useThresholdSet = not epicOverride and
        (xtarCount >= threshold or (swapOnNamed and target.Named()))
    local desiredSet = useThresholdSet and thresholdSet or belowThresholdSet
    local isCasting = me.Casting()

    -- Don't swap if currently casting
    if not isCasting and desiredSet and currentSet ~= desiredSet then
        BL.info(("Switching to %s Bandolier"):format(desiredSet))
        mq.cmdf('/bandolier activate "%s"', desiredSet)
        currentSet = desiredSet
    end

    mq.delay(250)
end
