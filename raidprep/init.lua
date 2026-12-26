---@type Mq
local mq = require("mq")
---@type BL
local BL = require("biggerlib")
--- @type ImGui
local imgui = require("ImGui")
--- @type Actors
local ActorsLib = require("actors")
local buffUI = require("raidprep.buffactors")
local burnsUI = require("raidprep.burns")
local addclickyUI = require("raidprep.addclicky")
local epicsUI = require("raidprep.epics")

BL.info("RaidPrep v1.92 Started")
mq.cmd("/plugin boxr load")

local openGUI = true
--local selectedScripts = {}
--local selectedClass = nil
local autoAssistAt = 99
local CampRadius = 60
local CampRadiusCaster = 60
local ChaseDistance = 15
local lastCasterRadiusUpdate = 0
local AoECount = 2
local BurnCount = 99
local StickHow = -1
local UseAoE = 0 -- 0=SET, 1=ON, 2=OFF
local RaidMode = false
local UseAlliance = 0
local UseMelee = 0 -- 0=SET, 1=All ON, 2=Priests Only, 3=Casters Only, 4=All OFF
local UseDS = 0 -- 0=SET, 1=ON, 2=OFF
local UseCures = 0 -- 0=SET, 1=ON, 2=OFF
local UseAEHeals = 0 -- 0=SET, 1=ON, 2=OFF
local RezState = 0 -- 0=SET, 1=ON, 2=OFF
--local BYOS = 0
--local pwwImg = mq.CreateTexture(mq.TLO.Lua.Dir() .. "/raidprep/PWW.png")
--local raidAssistOptions = { "${Raid.MainAssist[1].Name}", "${Raid.MainAssist[2].Name}", "${Raid.MainAssist[3].Name}" }
local selectedRaidAssist = "RA(ALL)"
local selectedRaidAssistCaster = "RA(Caster)"
local AllButSelfBind = "/noparse /dge /docommand /${Me.Class.ShortName}"
local AllIncludingSelfBind = "/noparse /dga /docommand /${Me.Class.ShortName}"

local applytoallChecked = false -- Controls whether to include self in CWTN commands
local scriptDir = debug.getinfo(1, "S").source:match("@(.*[\\/])") or ""
local settingsFile = scriptDir .. "raidprep_settings.lua"
local forceRefresh = 0
local isWindowMinimized = false
local windowHeight = 600 -- default height, will be adjusted when window is restored
local windowCollapsed = false -- Track ImGui window collapse (minimize) state
local collapseRequested = nil -- nil|true|false, one-shot request for /raidprep toggle
local topSectionCollapsed = false -- Track if top section is collapsed
local quickActionsStateLoaded = false -- Track if we've loaded the state from file

-- Global settings variables
local Global_DIS = false
local Global_ILS = false
local Global_DCK = false
local Global_FEI = false

-- CWTN state sharing (actors) for hover tooltips.
-- Reads live CWTN TLO values (not raidprep UI defaults) and shares them with other
-- raidprep instances on the actor network so tooltips can show per-character values.
local CWTN_STATE_ACTOR = 'raidprep_cwtn_state'
local cwtnPeerStates = {} -- [name] = { name, class, ts, values = { [key]=value } }
local cwtnStateActor = nil
local lastCwtnStateAnnounce = 0
local lastCwtnStateCleanup = 0

local function readCWTNTlo(member)
    local ok, value = pcall(function()
        local tlo = mq.TLO.CWTN
        if not tlo then return nil end
        local memberObj = tlo[member]
        if memberObj == nil then return nil end
        -- MQ TLO members may be callable userdata (not Lua functions). Try calling first.
        local callOk, v = pcall(function() return memberObj() end)
        if not callOk then
            -- Fall back to direct value/property access.
            v = memberObj
        end
        if v == nil then return nil end
        if type(v) == 'string' and v == '' then return nil end
        -- Convert MQ userdata-like values to Lua primitives when possible.
        local tv = type(v)
        if tv == 'number' or tv == 'string' or tv == 'boolean' then return v end
        -- Some TLO results stringify nicely but aren't primitives.
        local sOk, s = pcall(tostring, v)
        if sOk and s ~= nil and s ~= '' and s ~= 'NULL' and s ~= 'nil' then
            -- Prefer numeric strings as numbers for cleaner display.
            local n = tonumber(s)
            if n ~= nil and s:match('^%-?%d+%.?%d*$') then return n end
            return s
        end
        return nil
    end)
    if ok then return value end
    return nil
end

local function normalizeCWTNValue(v)
    if v == nil then return nil end
    local tv = type(v)
    if tv == 'number' or tv == 'boolean' then return v end
    if tv == 'string' then
        if v == '' or v == 'NULL' or v == 'null' or v == 'nil' then return nil end
        local n = tonumber(v)
        if n ~= nil and v:match('^%-?%d+%.?%d*$') then return n end
        return v
    end
    -- MQ userdata: tostring often yields the useful value.
    local ok, s = pcall(tostring, v)
    if not ok or s == nil then return nil end
    if s == '' or s == 'NULL' or s == 'null' or s == 'nil' then return nil end
    local n = tonumber(s)
    if n ~= nil and s:match('^%-?%d+%.?%d*$') then return n end
    if s == 'TRUE' or s == 'ON' then return true end
    if s == 'FALSE' or s == 'OFF' then return false end
    return s
end

local function formatCWTNValue(v)
    local nv = normalizeCWTNValue(v)
    if nv == nil then return 'n/a' end
    if type(nv) == 'boolean' then return nv and 'on' or 'off' end
    return tostring(nv)
end

-- Add new tooltip fields here. `key` is the display/storage key.
-- `read` should return a primitive/string/nil. Uses explicit member access (no dynamic indexing)
-- because MQ TLO userdata may not support Lua string indexing for member names.
-- Easy to extend later: add one entry + one drawCWTNPeerTooltip() call in the UI.
local CWTN_TOOLTIP_FIELDS = {
    {
        key = 'AutoAssistAt', label = 'AutoAssistAt',
        read = function()
            local t = mq.TLO.CWTN; if not t then return nil end
            local v = readCWTNTlo('AutoAssistAt'); if v ~= nil then return v end
            local ok, r = pcall(function() return t.AutoAssistAt() end); if ok and r ~= nil then return r end
            ok, r = pcall(function() return t.AutoAssistAt end); if ok and r ~= nil then local c,v2=pcall(function() return r() end); if c and v2~=nil then return v2 end end
            return nil
        end,
    },
    {
        key = 'CampRadius', label = 'CampRadius',
        read = function()
            local t = mq.TLO.CWTN; if not t then return nil end
            local v = readCWTNTlo('CampRadius'); if v ~= nil then return v end
            local ok, r = pcall(function() return t.CampRadius() end); if ok and r ~= nil then return r end
            return nil
        end,
    },
    {
        key = 'ChaseDistance', label = 'ChaseDistance',
        read = function()
            local t = mq.TLO.CWTN; if not t then return nil end
            local v = readCWTNTlo('ChaseDistance'); if v ~= nil then return v end
            local ok, r = pcall(function() return t.ChaseDistance() end); if ok and r ~= nil then return r end
            return nil
        end,
    },
    {
        key = 'AoECount', label = 'AoECount',
        read = function()
            local t = mq.TLO.CWTN; if not t then return nil end
            local v = readCWTNTlo('AoECount'); if v ~= nil then return v end
            local ok, r = pcall(function() return t.AoECount() end); if ok and r ~= nil then return r end
            return nil
        end,
    },
    {
        key = 'BurnCount', label = 'BurnCount',
        read = function()
            local t = mq.TLO.CWTN; if not t then return nil end
            local v = readCWTNTlo('BurnCount'); if v ~= nil then return v end
            local ok, r = pcall(function() return t.BurnCount() end); if ok and r ~= nil then return r end
            return nil
        end,
    },
    {
        key = 'StickHow', label = 'StickHow',
        read = function()
            local t = mq.TLO.CWTN; if not t then return nil end
            local v = readCWTNTlo('StickHow'); if v ~= nil then return v end
            local ok, r = pcall(function() return t.StickHow() end); if ok and r ~= nil then return r end
            return nil
        end,
    },
    {
        key = 'RaidMode', label = 'RaidMode',
        read = function()
            local t = mq.TLO.CWTN; if not t then return nil end
            local v = readCWTNTlo('RaidMode'); if v ~= nil then return v end
            local ok, r = pcall(function() return t.RaidMode() end); if ok and r ~= nil then return r end
            return nil
        end,
    },
    {
        key = 'UseCures', label = 'UseCures',
        read = function()
            local t = mq.TLO.CWTN; if not t then return nil end
            local v = readCWTNTlo('UseCures'); if v ~= nil then return v end
            local ok, r = pcall(function() return t.UseCures() end); if ok and r ~= nil then return r end
            ok, r = pcall(function() return t.Cures() end); if ok and r ~= nil then return r end
            return nil
        end,
    },
    {
        key = 'UseAlliance', label = 'UseAlliance',
        read = function()
            local t = mq.TLO.CWTN; if not t then return nil end
            local v = readCWTNTlo('UseAlliance'); if v ~= nil then return v end
            local ok, r = pcall(function() return t.UseAlliance() end); if ok and r ~= nil then return r end
            ok, r = pcall(function() return t.Alliance() end); if ok and r ~= nil then return r end
            return nil
        end,
    },
    {
        key = 'UseMelee', label = 'UseMelee',
        read = function()
            local t = mq.TLO.CWTN; if not t then return nil end
            local v = readCWTNTlo('UseMelee'); if v ~= nil then return v end
            local ok, r = pcall(function() return t.UseMelee() end); if ok and r ~= nil then return r end
            ok, r = pcall(function() return t.Melee() end); if ok and r ~= nil then return r end
            return nil
        end,
    },
}

local function readCWTNTloField(field)
    if type(field.read) == 'function' then
        local ok, result = pcall(field.read)
        if ok then return result end
        return nil
    end
    local key = field.tlo or field.key
    if type(key) == 'table' then key = key[1] end
    if type(key) ~= 'string' then return nil end
    return readCWTNTlo(key)
end

local function getLocalCWTNStateValues()
    local values = {}
    for _, field in ipairs(CWTN_TOOLTIP_FIELDS) do
        -- Send plain strings: actor message serialization drops boolean false (and nil),
        -- which made "off" values arrive as n/a on peers.
        values[field.key] = formatCWTNValue(readCWTNTloField(field))
    end
    return values
end

local function announceCWTNState()
    if not cwtnStateActor then return end
    local myName = mq.TLO.Me.CleanName() or 'Unknown'
    local myClass = mq.TLO.Me.Class.ShortName() or 'UNK'
    local payload = {
        id = 'cwtn_state',
        from = myName,
        class = myClass,
        ts = os.time(),
        values = getLocalCWTNStateValues(),
    }
    cwtnPeerStates[myName] = payload
    pcall(function()
        cwtnStateActor:send({ mailbox = CWTN_STATE_ACTOR, script = 'raidprep' }, payload)
    end)
end

local function requestCWTNState()
    if not cwtnStateActor then return end
    local myName = mq.TLO.Me.CleanName() or 'Unknown'
    pcall(function()
        cwtnStateActor:send({ mailbox = CWTN_STATE_ACTOR, script = 'raidprep' }, {
            id = 'cwtn_state_request',
            from = myName,
        })
    end)
end

local function handleCWTNStateMessage(message)
    local ok, err = pcall(function()
        local content = message()
        if type(content) ~= 'table' then return end
        local msgId = content.id
        local from = content.from
        if not msgId or not from then return end
        if from == (mq.TLO.Me.CleanName() or '') then return end

        if msgId == 'cwtn_state' then
            cwtnPeerStates[from] = {
                name = from,
                class = content.class or 'UNK',
                ts = tonumber(content.ts) or os.time(),
                values = type(content.values) == 'table' and content.values or {},
            }
        elseif msgId == 'cwtn_state_request' then
            -- Reply with our current state so new/joining clients populate quickly.
            announceCWTNState()
        end
    end)
    if not ok then
        print('[RaidPrep] CWTN state actor error: ' .. tostring(err))
    end
end

local function cleanupCWTNPeerStates()
    local now = os.time()
    for name, state in pairs(cwtnPeerStates) do
        local ts = tonumber(state.ts) or 0
        if (now - ts) > 30 then
            cwtnPeerStates[name] = nil
        end
    end
end

local function sortedPeerNames()
    local names = {}
    for name, _ in pairs(cwtnPeerStates) do
        table.insert(names, name)
    end
    table.sort(names, function(a, b) return tostring(a):lower() < tostring(b):lower() end)
    return names
end

local function getCWTNFieldDef(fieldKey)
    for _, field in ipairs(CWTN_TOOLTIP_FIELDS) do
        if field.key == fieldKey then return field end
    end
    return { key = fieldKey, tlo = fieldKey }
end

local function drawCWTNValueText(v)
    local nv = normalizeCWTNValue(v)
    local isOff = (nv == false) or (type(nv) == 'string' and nv:lower() == 'off')
    if isOff then
        imgui.PushStyleColor(ImGuiCol.Text, 1.0, 0.2, 0.2, 1.0) -- Red for off
    else
        imgui.PushStyleColor(ImGuiCol.Text, 0.0, 1.0, 0.0, 1.0) -- Green otherwise
    end
    imgui.Text(formatCWTNValue(v))
    imgui.PopStyleColor()
end

local function drawCWTNPeerTooltip(fieldKey, label)
    if not imgui.IsItemHovered() then return end
    local ok = pcall(function()
        imgui.BeginTooltip()
        imgui.Text(label or fieldKey)
        imgui.Separator()

        local fieldDef = getCWTNFieldDef(fieldKey)
        local myName = mq.TLO.Me.CleanName() or 'Unknown'
        local myValue = readCWTNTloField(fieldDef)
        -- Prefer the last announced local snapshot when available (same source peers see).
        local myState = cwtnPeerStates[myName]
        if myState and myState.values and myState.values[fieldKey] ~= nil then
            myValue = myState.values[fieldKey]
        end

        drawCWTNValueText(myValue)
        imgui.SameLine()
        imgui.Text(string.format('%s (%s) [you]', myName, tostring(mq.TLO.Me.Class.ShortName() or 'UNK')))

        local names = sortedPeerNames()
        local peerCount = 0
        for _, name in ipairs(names) do
            if name ~= myName then
                local st = cwtnPeerStates[name]
                local v = st and st.values and st.values[fieldKey] or nil
                drawCWTNValueText(v)
                imgui.SameLine()
                imgui.Text(string.format('%s (%s)', name, tostring(st.class or 'UNK')))
                peerCount = peerCount + 1
            end
        end

        if peerCount == 0 then
            imgui.Separator()
            imgui.TextDisabled('No other raidprep peers reporting.')
        end
        imgui.EndTooltip()
    end)
    if not ok then
        -- Tooltip rendering should never break the UI.
    end
end

-- Register the CWTN-state actor mailbox (separate from buffactors).
local function initCWTNStateActor()
    if cwtnStateActor then return true end
    local ok, actorOrErr = pcall(function()
        return ActorsLib.register(CWTN_STATE_ACTOR, handleCWTNStateMessage)
    end)
    if ok and actorOrErr then
        cwtnStateActor = actorOrErr
        announceCWTNState()
        requestCWTNState()
        print('[RaidPrep] CWTN state actor registered (' .. CWTN_STATE_ACTOR .. ')')
        return true
    end
    print('[RaidPrep] WARNING: Failed to register CWTN state actor: ' .. tostring(actorOrErr))
    return false
end

initCWTNStateActor()

-- Bind /rpepic command
mq.bind("/rpepic", function(...)
    local cmdArgs = {...}
    if #cmdArgs < 2 then
        BL.info("Usage: /rpepic <class> <on|off>")
        BL.info("Classes: bard, shaman, rogue")
        return
    end

    local class = cmdArgs[1]:lower()
    local action = cmdArgs[2]:lower()

    -- Validate class
    local validClasses = {bard = true, shaman = true, rogue = true}
    if not validClasses[class] then
        BL.info("Invalid class. Use: bard, shaman, or rogue")
        return
    end

    -- Validate action
    if action ~= "on" and action ~= "off" then
        BL.info("Invalid action. Use: on or off")
        return
    end

    -- Map class names to short names for MQ commands (same as Start/Stop buttons)
    local classShortNames = {
        bard = "BRD",
        shaman = "SHM",
        rogue = "ROG"
    }

    local shortName = classShortNames[class]
    local state = action == "on" and "1" or "0"

    -- Send direct epic toggle command to all toons of specified class (same format as Start/Stop)
    local cmd = string.format("/noparse /dga /if (${Me.Class.ShortName.Equal[%s]}) /rpepic_internal %s %s", shortName, class, state)
    mq.cmd(cmd)

    BL.info(string.format("Sent epic %s command to all %ss", action, class))
end)

-- Bind internal command that actually toggles the epic settings
mq.bind("/rpepic_internal", function(...)
    local cmdArgs = {...}
    if #cmdArgs < 2 then
        return
    end

    local class = cmdArgs[1]:lower()
    local state = cmdArgs[2]

    -- Call the epics handler function
    if epicsUI.handleRpepicCommand then
        epicsUI.handleRpepicCommand(class, state)
    end
end)

-- Minimize/maximize the RaidPrep window (same as the title bar collapse arrow).
mq.bind('/raidprep', function(...)
    local args = { ... }
    local action = tostring(args[1] or 'toggle'):lower()

    if action == 'toggle' then
        collapseRequested = not windowCollapsed
    elseif action == 'min' or action == 'minimize' or action == 'collapse' then
        collapseRequested = true
    elseif action == 'max' or action == 'maximize' or action == 'expand' or action == 'open' then
        collapseRequested = false
    elseif action == 'help' then
        print('Usage: /raidprep [toggle|minimize|maximize]')
    else
        print('Usage: /raidprep [toggle|minimize|maximize]')
    end
end)

-- Helper function to get the appropriate bind based on applytoallChecked
local function getCWTNBind()
    return applytoallChecked and AllIncludingSelfBind or AllButSelfBind
end

local function applySettings()
    mq.cmdf("%s autoAssistAt %d", getCWTNBind(), autoAssistAt)
    mq.cmdf("%s CampRadius %d", getCWTNBind(), CampRadius)
    mq.cmdf("%s ChaseDistance %d", getCWTNBind(), ChaseDistance)
    mq.cmdf("%s AoECount %d", getCWTNBind(), AoECount)
    mq.cmdf("%s BurnCount %d", getCWTNBind(), BurnCount)
    mq.cmdf("%s StickHow %d", getCWTNBind(), StickHow)

    mq.cmdf("%s useaoe %s", getCWTNBind(), UseAoE and "on" or "off")
    mq.cmdf("%s RaidMode %s", getCWTNBind(), RaidMode and "on" or "off")
    mq.cmdf("%s usealliance %s", getCWTNBind(), UseAlliance and "on" or "off")
    mq.cmdf("%s usemelee %s", getCWTNBind(), UseMelee and "on" or "off")
    mq.cmdf("%s usecures %s", getCWTNBind(), UseCures and "on" or "off")
    mq.cmdf("%s usesquall %s", getCWTNBind(), UseAEHeals and "on" or "off")

    -- Apply addclicky settings
    addclickyUI.applyAddclickySettings(applytoallChecked, AllIncludingSelfBind, AllButSelfBind)

    --mq.cmdf("%s byos %s", getCWTNBind(), BYOS and "on" or "off")

    if selectedRaidAssist and selectedRaidAssist ~= "Select RA" then
        mq.cmdf("%s RaidAssist %s", getCWTNBind(), selectedRaidAssist)
    end

    print("Settings applied to all toons.")
end

-- Helper functions for class-specific commands
local function sendToClasses(classes, command)
    -- classes: table of class short names like {"SHM", "BRD"}
    -- command: string like "use_epic_on"
    local classCondition = table.concat(classes, " || ${Me.Class.ShortName.Equal[")
    classCondition = "${Me.Class.ShortName.Equal[" .. classCondition .. "]"
    mq.cmd("/noparse /dga /if (" .. classCondition .. ") /docommand /${Me.Class.ShortName} " .. command)
end

local function sendToClass(class, command)
    -- class: string like "SHM" or "BRD"
    -- command: string like "use_epic_on"
    mq.cmd("/noparse /dga /if (${Me.Class.ShortName.Equal[" .. class .. "]) /docommand /${Me.Class.ShortName} " .. command)
end

-- Load settings from file
local function loadSettings()
    print("Attempting to load settings from: " .. settingsFile)
    local file = io.open(settingsFile, "r")
    if file then
        print("Successfully opened settings file")
        local content = file:read("*all")
        file:close()

        -- Execute the Lua file to load settings
        local chunk, err = load(content)
        if chunk then
            local settings = chunk()
            autoAssistAt = settings.autoAssistAt or autoAssistAt
            CampRadius = settings.CampRadius or CampRadius
            ChaseDistance = settings.ChaseDistance or ChaseDistance
            AoECount = settings.AoECount or AoECount
            BurnCount = settings.BurnCount or BurnCount
            StickHow = settings.StickHow or StickHow
            UseAoE = settings.UseAoE or UseAoE
            RaidMode = settings.RaidMode or RaidMode
            UseAlliance = settings.UseAlliance or UseAlliance
            UseMelee = settings.UseMelee or UseMelee
            UseDS = settings.UseDS or UseDS
            UseCures = settings.UseCures or UseCures
            UseAEHeals = settings.UseAEHeals or UseAEHeals
            --BYOS = settings.BYOS or BYOS
            selectedRaidAssist = settings.selectedRaidAssist or selectedRaidAssist
            selectedRaidAssistCaster = settings.selectedRaidAssistCaster or selectedRaidAssistCaster

            -- Load addclicky settings
            addclickyUI.loadAddclickySettings(settings)

            -- Load epics settings
            epicsUI.loadEpicsSettings(settings)

            applySettings()
            forceRefresh = 2 -- <-- trigger the UI to update
            print("Settings loaded successfully")
        else
            print("Error loading settings: " .. tostring(err))
        end
    else
        print("Settings file not found")
    end
end

-- Save settings to file
local function saveSettings()
    print("Attempting to save settings to: " .. settingsFile)

    -- Get the current working directory
    local currentDir = package.config:sub(1, 1) -- Get path separator
    print("Current directory: " .. currentDir)
    print("Full path: " .. currentDir .. settingsFile)

    local settings = {
        autoAssistAt = autoAssistAt,
        CampRadius = CampRadius,
        ChaseDistance = ChaseDistance,
        AoECount = AoECount,
        BurnCount = BurnCount,
        StickHow = StickHow,
        UseAoE = UseAoE,
        RaidMode = RaidMode,
        UseAlliance = UseAlliance,
        UseMelee = UseMelee,
        UseDS = UseDS,
        UseCures = UseCures,
        UseAEHeals = UseAEHeals,
        --BYOS = BYOS,
        selectedRaidAssist = selectedRaidAssist,
        selectedRaidAssistCaster = selectedRaidAssistCaster
    }

    -- Save addclicky settings
    addclickyUI.saveAddclickySettings(settings)

    -- Save epics settings
    epicsUI.saveEpicsSettings(settings)

    -- Create a Lua table definition
    local content = "return {\n"
    for k, v in pairs(settings) do
        if type(v) == "boolean" then
            content = content .. string.format("    %s = %s,\n", k, v and "true" or "false")
        elseif type(v) == "number" then
            content = content .. string.format("    %s = %d,\n", k, v)
        elseif type(v) == "string" then
            content = content .. string.format("    %s = \"%s\",\n", k, v)
        end
    end
    content = content .. "}\n"

    local file = io.open(settingsFile, "w")
    if file then
        print("Successfully opened file for writing")
        file:write(content)
        file:close()
        print("Settings saved successfully")
        applySettings() -- Apply the settings after saving
    else
        print("Failed to open file for writing")
    end
end

-- Load settings when script starts
--loadSettings()
--applySettings()

local selectedExpansion = "--Misc Scripts--"
local expansions = {
    "--Misc Scripts--",
    "Favors of Fortune",
    "Shattering of Ro",
    "The Outer Brood",
    "Laurion's Song",
    "Night of Shadows",
    "Terror of Luclin",
    "Claws of Veeshan",
    "Torment of Velious",
    "Misc Raids",
}

local expansionScripts = {
    ["--Misc Scripts--"] = { "BannerBack","BoxHUD", "ButtonMaster", "Chaincast", "EpicLaziness", "Eval", "GoldenPickPL", "GuildClicky", "Hemicfam","HunterHUD", "HunterHood", "LEM", "Magellan", "Moblist", "Multihunter", "Offtank", "Rez", "Slayer", "TankBandoSwap", "TCN", "Trophies" },
    ["Favors of Fortune"] = { "GuilePuzzle" },
    ["Shattering of Ro"] = { "Colossus", "EchoRaid", "EchoGear","Xanaxbar", "Spitetangle", "TheEgg" },
    ["The Outer Brood"] = { "BroodRaid", "ControlRoom", "DockoftheBay", "HHbearer","HPRaid", "LHeartRaid", "SilenceTheCannons", "ToECannons", "ToERitual" },
    ["Laurion's Song"] = { "AK", "FFBandoSwap", "HFRaid", "Moors", "PoMTato", "TFRaid" },
    ["Night of Shadows"] = { "Darklight", "OpenTheDoorBanes", "OpenTheDoorRunAway", "ShadowsMove" },
    ["Terror of Luclin"] = { "Doomshade", "FreeTheGoranga", "SheiBane", "AtenSilence" },
    ["Claws of Veeshan"] = { "Tantor" },
    ["Torment of Velious"] = { "Griklor", "ToFS3", "VelksRaid" },
    ["Misc Raids"] = { "23rdRaid", "25thRaid", }
}

local scriptTooltips = {
    -- Misc Scripts
    ["BannerBack"] = "Runs toon back to GH and takes banner back if they are in the Lobby",
    ["BoxHUD"] = "Heads-up display for boxed characters",
    ["ButtonMaster"] = "Customizable button interface for common commands",
    ["Chaincast"] = "Chain casts selected spells/AA's with conifguration",
    ["EpicLaziness"] = "Epic laziness script",
    ["Eval"] = "lua epxression evaluator",
    ["GoldenPickPL"] = "Uses the Golden Pick to hit each mob once during PL'ing",
    ["GuildClicky"] = "Manages guild hall zone port clickies",
    ["Hemicfam"] = "Casts Scrykin then Personal Hemic familiar",
    ["HunterHUD"] = "Tracks hunter achievements",
    ["HunterHood"] = "HunterHUD with added features",
    ["LEM"] = "lua event manager",
    ["Magellan"] = "/travelto zones with UI",
    ["Moblist"] = "Tracks spawns in a zone with UI",
    ["Multihunter"] = "Slayer helper",
    ["Offtank"] = "Allows selecting specific mobs or Xtargets to offtank automatically",
    ["Rez"] = "Handles rez acceptance and respawn",
    ["Slayer"] = "Tracks Slayer achievements across multiple toons",
    ["TankBandoSwap"] = "Will auto swap from 2H/DW to 1H/SH based on selected # of xtargets you have",
    ["TCN"] = "Tradeskill Consturction Next",
    ["Trophies"] = "Checks and snitches in /g and /rs if trophies are not on",

    -- Favors of Fortune scripts
    ["GuilePuzzle"] = "Handles the Guile Rack Puzzle during the Eriak raid",

    -- Shattering of Ro scripts
    ["Colossus"] = "Runs toons away from stone emote during the Colossus raid",
    ["EchoRaid"] = "Handles the low HP callout on Echo of Hate raid",
    ["EchoGear"] = "Un-equips and re-equips gear on Echo of Hate raid",
    ["Spitetangle"] = "Handles posion call out and rogues disarm traps during the Spitetangle raid",
    ["Xanaxbar"] = "Turns off all AE healing during the Xanaxbar raid",
    ["TheEgg"] = "Handles the run away during the Tallgongast, The Egg raid",

    -- The Outer Brood scripts
    ["SilenceTheCannons"] =
    "Runs away toons called out for the Overcharged Orbs emote during the Silence the Cannons raid",
    ["LHeartRaid"] = "Loots lenses and swaps targets on the bright/dark engergist during the Leviathan Heart raid",
    ["HPRaid"] = "Runs toons for the 2 cures and swaps stickhow's during the High Priest raid",
    ["DockoftheBay"] = "Runs the 4 toons to safe spots in the East tunnel during the Dock of the Bay raid",
    ["BroodRaid"] = "Runs toons to the south tunnel until debuff is gone during the Brood Architect raid",
    ["ControlRoom"] =
    "(Run only on the toon you want doing the /say) Will target and /say the correct phrases to the frog during the Control Room raid",
    ["ToERitual"] = "Run only on the driver of the group. Does the 4 colored circles thing during the ToE raid",
    ["ToECannons"] = "Run only on the driver of the group. Kills the Cannoneers thing during the ToE raid",
    ["HHbearer"] = "Handles bearer call out during the Hodstock raid",

    -- Add more tooltips for other scripts as needed
    ["AK"] = "Runs toons outside the fort to safe spots during the Ankexfen Keep raid",
    ["FFBandoSwap"] = "Bandolier swaps rogues/bards to stun whips during the Final Fugue raid",
    ["HFRaid"] = "Runs toons away on Shalowain emote and sends pets to kill eggs during the Hero's Forge raid",
    ["Moors"] = "Runs to safe spot on the Magus' aura during the Moors of Nokk raid",
    ["PoMTato"] = "Helper lua for getting Cold Potato achievement during the Plane of Mischief raid",
    ["TFRaid"] = "Runs toons away on the Seed of Hate debuff during the Timorous Falls raid",
    ["Darklight"] =
    "Runs toons away from the green aura if they get the Thinning Skin debuff during the Spirit Fades raid",
    ["OpenTheDoorBanes"] = "Auto cast corruption cure on the 3 dervishes during the When One Door Closes raid",
    ["OpenTheDoorRunAway"] = "Does a couple of the run aways during the When One Door Closes raid",
    ["FreeTheGoranga"] = "Runs toon to SE building out of LoS during the Free the Goranga raid",
    ["Griklor"] = "Called out toons will auto follow Griklor around during the Griklor the Restless raid",
    ["VelksRaid"] = "Can't remember, does stuff",
    ["ShadowsMove"] = "Handles the Setting Sun and Rising Sun emotes during the Firefall Pass raid",
    ["ToFS3"] = "Calls out which character and race is duplicated for ToFS #3 raid",
    ["Doomshade"] = "Runs characters to safe spots for the viral and doom emotes during the Doomshade raid",
    ["AtenSilence"] = "Does the silence run away on Aten Ha Ra raid or mission",
    ["23rdRaid"] = "Does the silence run away on 23rd Anni raid",
    ["25thRaid"] = "Does the Duck and Pick up Trash on 25th Anni raid",
}

local function drawluaTab()
    -- Expansion dropdown and Stop All button
    imgui.PushStyleColor(ImGuiCol.Text, 0.0, 8.85, 0.0, 1.0) -- Expansion text color
    imgui.Text("Expansion:")
    imgui.PopStyleColor()
    imgui.SameLine()
    imgui.SetNextItemWidth(150) -- Set width for the combo box
    if imgui.BeginCombo("##Expansion", selectedExpansion or "Select...") then
        for _, expansion in ipairs(expansions) do
            if imgui.Selectable(expansion, selectedExpansion == expansion) and selectedExpansion ~= expansion then
                selectedExpansion = expansion
                --selectedScripts = {}
                print("Selected Expansion: " .. expansion)
            end
        end
        imgui.EndCombo()
    end


    -- Check for selected expansion
    if selectedExpansion and expansionScripts[selectedExpansion] then
        imgui.Separator()
        imgui.Columns(2, "ScriptsColumns", true) -- Divider
        imgui.SetColumnWidth(0, 140)

        -- Column headers in lime green
        imgui.PushStyleColor(ImGuiCol.Text, 0.0, 8.85, 0.0, 1.0) -- Scripts text color
        imgui.Text("Scripts:")
        imgui.NextColumn()
        imgui.PushStyleColor(ImGuiCol.Text, 0.0, 8.85, 0.0, 1.0) -- Command text color
        imgui.Text("Command:")
        imgui.PopStyleColor(2)                                   -- Pop both style colors
        imgui.NextColumn()

        for _, script in ipairs(expansionScripts[selectedExpansion]) do
            -- Column 1: script name
            imgui.Text(script)
            if imgui.IsItemHovered() then
                imgui.BeginTooltip()
                imgui.Text(scriptTooltips[script] or (script .. " Script"))
                imgui.EndTooltip()
            end

            -- Additional command for GuildClicky - execute /gc show
            if script == "GuildClicky" then
                imgui.SameLine()
                if imgui.Button("Show", 40, 18) then
                    print("Executing /gc show: " .. script)
                    mq.cmdf("/squelch /gc show")
                end
                if imgui.IsItemHovered() then
                    imgui.BeginTooltip()
                    imgui.Text("Toggle /gc show")
                    imgui.EndTooltip()
                end
            end

            -- Rez toggle button
            if script == "Rez" then
                imgui.SameLine()
                local stateText = { "SET", "ON", "OFF" }
                local buttonState = RezState + 1
                local stateColor
                if RezState == 0 then
                    stateColor = { 0.5, 0.5, 0.5, 1.0 } -- Grey for SET
                elseif RezState == 1 then
                    stateColor = { 0.0, 1.0, 0.0, 1.0 } -- Green for ON
                else
                    stateColor = { 1.0, 0.0, 0.0, 1.0 } -- Red for OFF
                end

                imgui.PushStyleColor(ImGuiCol.Text, unpack(stateColor))
                if imgui.Button(stateText[buttonState], 50, 18) then
                    RezState = (RezState + 1) % 3
                    if RezState == 1 then
                        mq.cmd("/dga /rez accept on")
                        print("Rez accept set to ON")
                    elseif RezState == 2 then
                        mq.cmd("/dga /rez accept off")
                        print("Rez accept set to OFF")
                    end
                end
                imgui.PopStyleColor()
                if imgui.IsItemHovered() then
                    imgui.BeginTooltip()
                    imgui.Text("Toggle the rez plugin accept ON/OFF")
                    imgui.Text("Set to OFF if using the Rez lua")
                    imgui.EndTooltip()
                end
            end

            -- Additional command for Trophies - execute /lua run trophieson
            if script == "Trophies" then
                imgui.SameLine()
                if imgui.Button("Upgrade", 57, 18) then
                    print("Executing trophies upgrade: " .. script)
                    mq.cmdf("/dga /lua run trophieson")
                end
                -- Check for right-click
                if imgui.IsItemClicked(1) then
                    print("Executing tribute and trophy commands: " .. script)
                    mq.cmdf("/dga /tribute personal on")
                    mq.cmdf("/dga /trophy personal on")
                end
                if imgui.IsItemHovered() then
                    imgui.BeginTooltip()
                    imgui.Text("Left-Click: 'Upgrades' the top 8 trophies if not already activated")
                    imgui.Text("Right-Click: Enable tribute and trophy personal")
                    imgui.EndTooltip()
                end
            end

            imgui.NextColumn()

            -- Column 2: Dannet command Buttons
            imgui.PushID(script)

            if imgui.Button("S") then
                print("Running script on self: " .. script)
                mq.cmdf("/lua run %s", script)
            end
            if imgui.IsItemHovered() then
                imgui.BeginTooltip()
                imgui.Text("Run " .. script .. " on self")
                imgui.EndTooltip()
            end
            imgui.SameLine()

            if imgui.Button("A") then
                print("Running script on all: " .. script)
                mq.cmdf("/squelch /dga /lua run %s", script)
            end
            if imgui.IsItemHovered() then
                imgui.BeginTooltip()
                imgui.Text("Run " .. script .. " on all")
                imgui.EndTooltip()
            end
            imgui.SameLine()

            if imgui.Button("ABS") then
                print("Running script on all but self: " .. script)
                mq.cmdf("/squelch /dge /lua run %s", script)
            end
            if imgui.IsItemHovered() then
                imgui.BeginTooltip()
                imgui.Text("Run " .. script .. " on all but self")
                imgui.EndTooltip()
            end
            imgui.SameLine()

            if imgui.Button("Stop") then
                print("Stopping script on all: " .. script)
                mq.cmdf("/squelch /dga /lua stop %s", script)
            end
            if imgui.IsItemHovered() then
                imgui.BeginTooltip()
                imgui.Text("Stop " .. script .. " on all")
                imgui.EndTooltip()
            end

            imgui.PopID()
            imgui.NextColumn()
        end


        imgui.Columns(1)
    end
end

--Class Tab UI
local function drawClassTab()
    imgui.Separator()
    imgui.Columns(2, "##class_columns")
    imgui.SetColumnWidth(0, 75) -- fixed width for left column

    -- Global settings section
    imgui.Columns(1, "##global_section") -- Use single column for Global section

    -- Center the "Global" text
    local globalTextWidth = imgui.CalcTextSize("Global")
    local availableWidth = imgui.GetContentRegionAvail()
    local globalTextX = (availableWidth - globalTextWidth) / 2
    imgui.SetCursorPosX(globalTextX)

    imgui.PushStyleColor(ImGuiCol.Text, 0.0, 8.85, 0.0, 1.0) -- Lime green text
    imgui.Text("Global")
    imgui.PopStyleColor()

    imgui.PushID("Global")
    local rowY = imgui.GetCursorPosY()
    local startX = imgui.GetCursorPosX()
    local slotWidth = 70 -- spacing between checkbox slots

    local globalSettings = {
        { label = "ADM", var = Global_DIS, cmd = AllIncludingSelfBind .. " autodismount on", offcmd = AllIncludingSelfBind .. " autodismount off", tooltip = "Auto Dismount" },
        { label = "ARI", var = Global_ILS, cmd = AllIncludingSelfBind .. " autoremoveillusion on", offcmd = AllIncludingSelfBind .. " autoremoveillusion off", tooltip = "Auto Remove Illusion" },
        { label = "ASD", var = Global_DCK, cmd = AllIncludingSelfBind .. " autostandonduck on", offcmd = AllIncludingSelfBind .. " autostandonduck off", tooltip = "Auto Stand on Duck" },
        { label = "ASF", var = Global_FEI, cmd = AllIncludingSelfBind .. " autostandonfeign on", offcmd = AllIncludingSelfBind .. " autostandonfeign off", tooltip = "Auto Stand on Feign" }
    }

    -- Calculate position for 4 checkboxes with DIS at fixed left position
    local totalWidth = #globalSettings * slotWidth
    local startX_fixed = 5 -- Fixed starting position (minimal left padding)

    for i, setting in ipairs(globalSettings) do
        imgui.SetCursorPos(startX_fixed + (i - 1) * slotWidth, rowY)

        local varName = "Global_" .. setting.label
        _G[varName] = _G[varName] or false
        local checked, changed = imgui.Checkbox(setting.label, _G[varName])
        _G[varName] = checked

        if imgui.IsItemHovered() and setting.tooltip then
            imgui.BeginTooltip()
            imgui.TextUnformatted(setting.tooltip)
            imgui.EndTooltip()
        end

        if changed then
            if checked then
                mq.cmd(setting.cmd)
            elseif setting.offcmd then
                mq.cmd(setting.offcmd)
            end
        end
    end
    imgui.PopID()

    -- Gold separator line
    imgui.PushStyleColor(ImGuiCol.Separator, 1.0, 0.84, 0.0, 1.0) -- Gold color
    imgui.Separator()
    imgui.PopStyleColor()

    imgui.Columns(2, "##class_abilities_columns")
    imgui.SetColumnWidth(0, 75) -- fixed width for left column

    -- Column headers in lime green
    imgui.PushStyleColor(ImGuiCol.Text, 0.0, 8.85, 0.0, 1.0) -- Class and Commandtext color
    imgui.Text("Class")
    imgui.NextColumn()
    imgui.Text("Command")
    imgui.PopStyleColor()
    imgui.NextColumn()

    local classAbilities = {
        Bard = {
            { label = "CHR", cmd = "/squelch /dga /brd UseCharm on", offcmd = "/squelch /dga /brd UseCharm off", tooltip = "UseCharm" },
            { label = "MST", cmd = "/squelch /dga /brd UseMezST on",       offcmd = "/squelch /dga /brd UseMezST off",       tooltip = "MezST" },
            { label = "MAE", cmd = "/squelch /dga /brd UseMezAoE on",      offcmd = "/squelch /dga /brd UseMezAoE off",      tooltip = "MezAoE" }
        },
        Beastlord = {
            { label = "FEI", cmd = "/squelch /dga /bst UseFeign on",  offcmd = "/squelch /dga /bst UseFeign off",  tooltip = "Feign" },
            { label = "SAL", cmd = "/squelch /dga /bst SlowAll on",   offcmd = "/squelch /dga /bst SlowAll off",   tooltip = "SlowAll" },
            { label = "SAN", cmd = "/squelch /dga /bst SlowNamed on", offcmd = "/squelch /dga /bst SlowNamed off", tooltip = "SlowNamed" }
        },
        Berserker = {
            { label = "DEV", cmd = "/squelch /dga /ber UseDevAssault on", offcmd = "/squelch /dga /ber UseDevAssault off", tooltip = "DevAssault" },
            { label = "FRZ", cmd = "/squelch /dga /ber UseFrenzied on",   offcmd = "/squelch /dga /ber UseFrenzied off",   tooltip = "Frenzied" },
            { label = "CRY", cmd = "/squelch /dga /ber UseWarCry on",     offcmd = "/squelch /dga /ber UseWarCry off",     tooltip = "WarCry" }
        },
        Cleric = {
            { label = "SPL", cmd = "/squelch /dga /clr MemSplash on",      offcmd = "/squelch /dga /clr MemSplash off",      tooltip = "MemSplash" },
            { label = "ANT", cmd = "/squelch /dga /clr UseAnticipated on", offcmd = "/squelch /dga /clr UseAnticipated off", tooltip = "Anticipated" },
            { label = "RET", cmd = "/squelch /dga /clr UseRetort on",      offcmd = "/squelch /dga /clr UseRetort off",      tooltip = "Retort" }
        },
        Enchanter = {
            { label = "MST", cmd = "/squelch /dga /enc UseMez on",      offcmd = "/squelch /dga /enc UseMez off",      tooltip = "UseMez" },
            { label = "MAE", cmd = "/squelch /dga /enc UseMezAoE on",      offcmd = "/squelch /dga /enc UseMezAoE off",      tooltip = "MezAoE" },
            { label = "CHR", cmd = "/squelch /dga /enc UseCharm on",      offcmd = "/squelch /dga /enc UseCharm off",      tooltip = "UseCharm" }
        },
        Monk = {
            { label = "DEV", cmd = "/squelch /dga /mnk UseDevAssault on",  offcmd = "/squelch /dga /mnk UseDevAssault off",  tooltip = "DevAssault" },
            { label = "DES", cmd = "/squelch /dga /mnk UseDestructive on", offcmd = "/squelch /dga /mnk UseDestructive off", tooltip = "Destructive" },
            { label = "FEI", cmd = "/squelch /dga /mnk UseFeign on",       offcmd = "/squelch /dga /mnk UseFeign off",       tooltip = "Feign" }
        },
        Paladin = {
            { label = "SCO", cmd = "/squelch /dga /pal SplashCureOnly on", offcmd = "/squelch /dga /pal SplashCureOnly off", tooltip = "SplashCureOnly" },
            { label = "AOV", cmd = "/squelch /dga /pal UseActofValor on",  offcmd = "/squelch /dga /pal UseActofValor off",  tooltip = "ActofValor" },
            { label = "CAL", cmd = "/squelch /dga /pal UseDivineCall on",  offcmd = "/squelch /dga /pal UseDivineCall off",  tooltip = "DivineCall" }
        },
        Rogue = {
            { label = "ACG", cmd = "/squelch /dga /rog AutoCorpseGrab on",   offcmd = "/squelch /dga /rog AutoCorpseGrab off",   tooltip = "AutoCorpseGrab" },
            { label = "LIG", cmd = "/squelch /dga /rog UseLigamentSlice on", offcmd = "/squelch /dga /rog UseLigamentSlice off", tooltip = "LigamentSlice" },
            { label = "PET", cmd = "/squelch /dga /rog UsePet on",           offcmd = "/squelch /dga /rog UsePet off",           tooltip = "UsePet" }
        },
        SK = {
            { label = "INS", cmd = "/squelch /dga /shd UseInsidious on", offcmd = "/squelch /dga /shd UseInsidious off", tooltip = "Insidious" },
            { label = "PET", cmd = "/squelch /dga /shd UsePet on",       offcmd = "/squelch /dga /shd UsePet off",       tooltip = "Pet" },
            { label = "FEI", cmd = "/squelch /dga /shd UseFeign on",     offcmd = "/squelch /dga /shd UseFeign off",     tooltip = "Feign" }
        },
        Shaman = {
            { label = "CUR", cmd = "/squelch /dga /shm MemCureAll on", offcmd = "/squelch /dga /shm MemCureAll off", tooltip = "MemCureAll" },
            { label = "DOT", cmd = "/squelch /dga /shm UseDot on",     offcmd = "/squelch /dga /shm UseDot off",     tooltip = "Dot" },
            { label = "PET", cmd = "/squelch /dga /shm UsePet on",     offcmd = "/squelch /dga /shm UsePet off",     tooltip = "Pet" }
        },
        Warrior = {
            { label = "T2D", cmd = "/squelch /dga /war T2DefenseOnly on", offcmd = "/squelch /dga /war T2DefenseOnly off", tooltip = "T2DefenseOnly" },
            { label = "FRT", cmd = "/squelch /dga /war UseFortitude on",  offcmd = "/squelch /dga /war UseFortitude off",  tooltip = "Fortitude" },
            { label = "PHM", cmd = "/squelch /dga /war UsePhantom on",    offcmd = "/squelch /dga /war UsePhantom off",    tooltip = "Phantom" }
        },
    }

    for _, class in ipairs({
        "Bard", "Beastlord", "Berserker", "Cleric",
        "Enchanter", "Monk", "Paladin",
        "Rogue", "SK", "Shaman", "Warrior",
    }) do
        -- Column 1: Class name (default color)
        imgui.Text(class)
        imgui.NextColumn()

        imgui.PushID(class)
        local abilities = classAbilities[class]
        if abilities then
            local rowY = imgui.GetCursorPosY()
            local startX = imgui.GetCursorPosX()
            local slotWidth = 70 -- spacing between checkbox slots

            for i, ability in ipairs(abilities) do
                imgui.SetCursorPos(startX + (i - 1) * slotWidth, rowY)

                local varName = class .. "_" .. ability.label
                _G[varName] = _G[varName] or false
                local checked, changed = imgui.Checkbox(ability.label, _G[varName])
                _G[varName] = checked

                if imgui.IsItemHovered() and ability.tooltip then
                    imgui.BeginTooltip()
                    imgui.TextUnformatted(ability.tooltip)
                    imgui.EndTooltip()
                end

                if changed then
                    if checked then
                        mq.cmd(ability.cmd)
                    elseif ability.offcmd then
                        mq.cmd(ability.offcmd)
                    end
                end
            end
        else
            imgui.PushStyleColor(ImGuiCol.Text, 0.0, 1.0, 0.0, 1.0) -- Lime green text
            imgui.Text("No Abilities Defined")
            imgui.PopStyleColor()
        end
        imgui.PopID()
        imgui.NextColumn()
    end

    imgui.Columns(1)
end



--CWTN Tab
local function drawCWTNTab()
    if forceRefresh > 0 then
        forceRefresh = forceRefresh - 1
    end

    -- Load quick actions collapse state from file
    local quickActionsStateFile = scriptDir .. "quickactions_state.txt"
    local function loadQuickActionsState()
        local file = io.open(quickActionsStateFile, "r")
        if file then
            local content = file:read("*all")
            file:close()
            if content == "collapsed" then
                topSectionCollapsed = true
            elseif content == "expanded" then
                topSectionCollapsed = false
            end
        end
    end

    -- Save quick actions collapse state to file
    local function saveQuickActionsState()
        local file = io.open(quickActionsStateFile, "w")
        if file then
            local state = topSectionCollapsed and "collapsed" or "expanded"
            file:write(state)
            file:close()
        end
    end

    -- Load state on first draw
    if not quickActionsStateLoaded then
        loadQuickActionsState()
        quickActionsStateLoaded = true
    end

    imgui.Separator()

    -- LEFT COLUMN: All current settings
    -- Utility to wrap settings
    local function updateSetting(label, currentValue, updateFn)
        local old = currentValue
        imgui.PushItemWidth(100) -- Adjust slider width here
        if forceRefresh > 0 then
            imgui.SetNextItemWidth(100)
            imgui.SetKeyboardFocusHere()
        end
        currentValue = imgui.InputInt(label, currentValue)
        imgui.PopItemWidth()
        if currentValue ~= old then
            updateFn(currentValue)
            forceRefresh = 0
        end
        return currentValue
    end

    -- AutoAssistAt
    imgui.PushStyleColor(ImGuiCol.Text, 0.0, 1.0, 0.0, 1.0) -- Green color for number
    autoAssistAt = updateSetting("##AutoAssistAt", autoAssistAt, function(val)
        mq.cmdf("%s autoAssistAt %d", getCWTNBind(), val)
        print(string.format("Set AutoAssistAt to %d", val))
    end)
    imgui.PopStyleColor()
    imgui.SameLine()
    imgui.Text("AutoAssistAt")
    drawCWTNPeerTooltip('AutoAssistAt', 'AutoAssistAt')

    -- CampRadius
    imgui.PushStyleColor(ImGuiCol.Text, 0.0, 1.0, 0.0, 1.0) -- Green color for number
    CampRadius = updateSetting("##CampRadius", CampRadius, function(val)
        mq.cmdf("%s CampRadius %d", getCWTNBind(), val)
        print(string.format("Set CampRadius to %d", val))
    end)
    imgui.PopStyleColor()
    imgui.SameLine()
    imgui.Text("CampRadius(All)")
    drawCWTNPeerTooltip('CampRadius', 'CampRadius')

    -- CampRadius for casters
    imgui.PushStyleColor(ImGuiCol.Text, 0.0, 1.0, 0.0, 1.0) -- Green color for number
    CampRadiusCaster = updateSetting("##CampRadiusCaster", CampRadiusCaster, function(val)
        local now = mq.gettime()
        if now - lastCasterRadiusUpdate > 100 then -- Throttle to once every 500ms
            local bindPrefix = applytoallChecked and "/dga" or "/dge"
            mq.cmdf("%s /docommand /enc campradius %d", bindPrefix, val)
            mq.cmdf("%s /docommand /nec campradius %d", bindPrefix, val)
            mq.cmdf("%s /docommand /wiz campradius %d", bindPrefix, val)
            mq.cmdf("%s /docommand /mag campradius %d", bindPrefix, val)
            mq.cmdf("%s /docommand /dru campradius %d", bindPrefix, val)
            print(string.format("Set CampRadius(Caster) to %d", val))
            lastCasterRadiusUpdate = now
        end
    end)
    imgui.PopStyleColor()
    imgui.SameLine()
    imgui.Text("CampRadius(Caster)")
    drawCWTNPeerTooltip('CampRadius', 'CampRadius')

    -- ChaseDistance
    imgui.PushStyleColor(ImGuiCol.Text, 0.0, 1.0, 0.0, 1.0) -- Green color for number
    ChaseDistance = updateSetting("##ChaseDistance", ChaseDistance, function(val)
        mq.cmdf("%s ChaseDistance %d", getCWTNBind(), val)
        print(string.format("Set ChaseDistance to %d", val))
    end)
    imgui.PopStyleColor()
    imgui.SameLine()
    imgui.Text("ChaseDistance")
    drawCWTNPeerTooltip('ChaseDistance', 'ChaseDistance')

    -- AoECount
    imgui.PushStyleColor(ImGuiCol.Text, 0.0, 1.0, 0.0, 1.0) -- Green color for number
    AoECount = updateSetting("##AoECount", AoECount, function(val)
        mq.cmdf("%s AoECount %d", getCWTNBind(), val)
        print(string.format("Set AoECount to %d", val))
    end)
    imgui.PopStyleColor()
    imgui.SameLine()
    imgui.Text("AoECount")
    drawCWTNPeerTooltip('AoECount', 'AoECount')

    -- BurnCount
    imgui.PushStyleColor(ImGuiCol.Text, 0.0, 1.0, 0.0, 1.0) -- Green color for number
    BurnCount = updateSetting("##BurnCount", BurnCount, function(val)
        mq.cmdf("%s BurnCount %d", getCWTNBind(), val)
        print(string.format("Set BurnCount to %d", val))
    end)
    imgui.PopStyleColor()
    imgui.SameLine()
    imgui.Text("BurnCount")
    drawCWTNPeerTooltip('BurnCount', 'BurnCount')

    -- StickHow combo box with label to the right
    local stickHowOptions = {
        [0] = "0 - Behind 10",
        [1] = "1 - Left 10",
        [2] = "2 - Right 10",
        [3] = "3 - Front 10",
        [4] = "4 - Behind 25",
        [5] = "5 - Left 25",
        [6] = "6 - Right 25",
        [7] = "7 - Front 25",
        [8] = "8 - Front 30",
        [9] = "9 - 35 Ranger",
    }

    imgui.PushItemWidth(110)
    local preview = stickHowOptions[StickHow] or "Select..."
    -- Set text color for the preview
    if preview == "Select..." then
        imgui.PushStyleColor(ImGuiCol.Text, 0.5, 0.5, 0.5, 1.0) -- Gray text for "Select..."
    else
        imgui.PushStyleColor(ImGuiCol.Text, 0.0, 1.0, 0.0, 1.0) -- Green text for selected option
    end

    if imgui.BeginCombo("##StickHow", preview) then
        imgui.PopStyleColor() -- Pop the color for the dropdown items
        for index, label in pairs(stickHowOptions) do
            local isSelected = (StickHow == index)
            -- Set text color for selected item in dropdown
            if isSelected then
                imgui.PushStyleColor(ImGuiCol.Text, 0.0, 1.0, 0.0, 1.0) -- Green text for selected item
            end
            if imgui.Selectable(label, isSelected) then
                if not isSelected then
                    StickHow = index
                    if StickHow == 9 then
                        local bindPrefix = applytoallChecked and "/noparse /dga /docommand /rng" or "/noparse /dge /docommand /rng"
                        mq.cmdf("%s StickHow %d", bindPrefix, StickHow)
                    else
                        mq.cmdf("%s StickHow %d", getCWTNBind(), StickHow)
                    end
                    print("Set StickHow to " .. label)
                end
            end
            if isSelected then
                imgui.SetItemDefaultFocus()
                imgui.PopStyleColor() -- Pop the green color
            end
        end
        imgui.EndCombo()
    else
        imgui.PopStyleColor() -- Pop the color if combo is not open
    end
    imgui.PopItemWidth()

    imgui.SameLine()
    -- Keep the label gold
    imgui.PushStyleColor(ImGuiCol.Text, 1.0, 0.84, 0.0, 1.0) -- Gold color
    imgui.Text("StickHow")
    imgui.PopStyleColor()
    drawCWTNPeerTooltip('StickHow', 'StickHow')

    -- RaidMode toggle
    local prevRaidMode = RaidMode
    RaidMode = imgui.Checkbox("RaidMode", RaidMode)
    drawCWTNPeerTooltip('RaidMode', 'RaidMode')
    if RaidMode ~= prevRaidMode then
        local toggleCmd = RaidMode and "on" or "off"
        mq.cmdf("%s RaidMode %s", getCWTNBind(), toggleCmd)
        print(string.format("Set RaidMode to %s", toggleCmd))
    end

    -- Raid Assist dropdown
    imgui.SameLine()
    --imgui.Text(":")
    imgui.SameLine()

    -- Fetch current assist names
    local assistOptions = {}
    for i = 1, 3 do
        local name = mq.TLO.Raid.MainAssist(i).Name()
        if name and name ~= "" then
            table.insert(assistOptions, name)
        end
    end

    if #assistOptions == 0 then
        assistOptions = { "None" }
    end

    -- Combo UI
    imgui.PushItemWidth(100) -- limit width

    -- Set text color for the preview
    local preview = selectedRaidAssist or "RA(ALL)"
    if preview == "RA(ALL)" then
        imgui.PushStyleColor(ImGuiCol.Text, 0.5, 0.5, 0.5, 1.0) -- Gray text for "RA(ALL)"
    else
        imgui.PushStyleColor(ImGuiCol.Text, 0.0, 1.0, 0.0, 1.0) -- Green text for selected RA
    end

    if imgui.BeginCombo("##RaidAssist", preview) then
        imgui.PopStyleColor() -- Pop the color for the dropdown items

        for _, assist in ipairs(assistOptions) do
            local isSelected = (assist == selectedRaidAssist)
            -- Set text color for selected item in dropdown
            if isSelected then
                imgui.PushStyleColor(ImGuiCol.Text, 0.0, 1.0, 0.0, 1.0) -- Green text for selected item
            end

            if imgui.Selectable(assist, isSelected) then
                -- Only send command if the selection is actually changing
                if not isSelected then
                    selectedRaidAssist = assist
                    mq.cmdf("%s RaidAssist %s", getCWTNBind(), selectedRaidAssist)
                    print("Set RaidAssist to " .. selectedRaidAssist)
                end
            end

            if isSelected then
                imgui.SetItemDefaultFocus()
                imgui.PopStyleColor() -- Pop the green color
            end
        end

        imgui.EndCombo()
    else
        imgui.PopStyleColor() -- Pop the green color if combo is not open
    end

    imgui.PopItemWidth()

    -- Raid Assist Caster dropdown
    imgui.SameLine()

    -- Fetch current assist names (same options as RA(ALL))
    local assistOptionsCaster = {}
    for i = 1, 3 do
        local name = mq.TLO.Raid.MainAssist(i).Name()
        if name and name ~= "" then
            table.insert(assistOptionsCaster, name)
        end
    end

    if #assistOptionsCaster == 0 then
        assistOptionsCaster = { "None" }
    end

    -- Combo UI
    imgui.PushItemWidth(100) -- limit width

    -- Set text color for the preview
    local previewCaster = selectedRaidAssistCaster or "RA(Caster)"
    if previewCaster == "RA(Caster)" then
        imgui.PushStyleColor(ImGuiCol.Text, 0.5, 0.5, 0.5, 1.0) -- Gray text for "RA(Caster)"
    else
        imgui.PushStyleColor(ImGuiCol.Text, 0.0, 1.0, 0.0, 1.0) -- Green text for selected RA
    end

    if imgui.BeginCombo("##RaidAssistCaster", previewCaster) then
        imgui.PopStyleColor() -- Pop the color for the dropdown items

        for _, assist in ipairs(assistOptionsCaster) do
            local isSelected = (assist == selectedRaidAssistCaster)
            -- Set text color for selected item in dropdown
            if isSelected then
                imgui.PushStyleColor(ImGuiCol.Text, 0.0, 1.0, 0.0, 1.0) -- Green text for selected item
            end

            if imgui.Selectable(assist, isSelected) then
                -- Only send command if the selection is actually changing
                if not isSelected then
                    selectedRaidAssistCaster = assist
                    -- Send raidassist command to caster classes only (enc, nec, wiz, mag, dru)
                    local bindPrefix = applytoallChecked and "/dga" or "/dge"
                    mq.cmdf("%s /multiline ; /docommand /enc raidassist %s; /docommand /nec raidassist %s; /docommand /wiz raidassist %s; /docommand /mag raidassist %s; /docommand /dru raidassist %s", bindPrefix, selectedRaidAssistCaster, selectedRaidAssistCaster, selectedRaidAssistCaster, selectedRaidAssistCaster, selectedRaidAssistCaster)
                    print(string.format("Set RaidAssist(Caster) to %s", selectedRaidAssistCaster))
                end
            end

            if isSelected then
                imgui.SetItemDefaultFocus()
                imgui.PopStyleColor() -- Pop the green color
            end
        end

        imgui.EndCombo()
    else
        imgui.PopStyleColor() -- Pop the green color if combo is not open
    end

    imgui.PopItemWidth()

    --[[  -- Comment start
    imgui.SameLine()
    local byosText = "BYOS: "
    local byosStateText = { "SET", "ON", "OFF" }
    local byosButtonState = BYOS + 1

    -- Set text color based on state
    local stateColor
    if BYOS == 0 then
        stateColor = { 0.5, 0.5, 0.5, 1.0 } -- Grey for SET
    elseif BYOS == 1 then
        stateColor = { 0.0, 1.0, 0.0, 1.0 } -- Green for ON
    else
        stateColor = { 1.0, 0.0, 0.0, 1.0 } -- Red for OFF
    end

    -- Draw "BYOS:" in gold
    imgui.PushStyleColor(ImGuiCol.Text, 1.0, 0.84, 0.0, 1.0) -- Gold color
    imgui.Text(byosText)
    imgui.PopStyleColor()

    -- Draw the state text with appropriate color
    imgui.SameLine(0, 0)        -- No spacing between text elements
    imgui.PushStyleColor(ImGuiCol.Text, unpack(stateColor))
    imgui.PushID("byos_button") -- Add this line
    if imgui.Button(byosStateText[byosButtonState]) then
        BYOS = (BYOS + 1) % 3
        if BYOS == 1 then
            mq.cmdf("/squelch %s byos on", getCWTNBind())
            print("Set BYOS to ON")
        elseif BYOS == 2 then
            mq.cmdf("/squelch %s byos off", getCWTNBind())
            print("Set BYOS to OFF")
        end
    end
    imgui.PopID() -- Add this line
    imgui.PopStyleColor()
--]] -- Comment end

    -- Gold separator line
    imgui.Separator()
    imgui.PushStyleColor(ImGuiCol.Separator, 1.0, 0.84, 0.0, 1.0) -- Gold color
    imgui.Separator()
    imgui.PopStyleColor()

    --imgui.NewLine()
    imgui.Columns(1)

    -- Cures toggle
    local curesText = "Cures: "
    local curesStateText = { "SET", "ON", "OFF" }
    local curesButtonState = UseCures + 1

    -- Set text color based on state
    local curesStateColor
    if UseCures == 0 then
        curesStateColor = { 0.5, 0.5, 0.5, 1.0 } -- Grey for SET
    elseif UseCures == 1 then
        curesStateColor = { 0.0, 1.0, 0.0, 1.0 } -- Green for ON
    else
        curesStateColor = { 1.0, 0.0, 0.0, 1.0 } -- Red for OFF
    end

    -- Draw "Cures:" in gold
    imgui.PushStyleColor(ImGuiCol.Text, 1.0, 0.84, 0.0, 1.0) -- Gold color
    imgui.Text(curesText)
    imgui.PopStyleColor()
    drawCWTNPeerTooltip('UseCures', 'UseCures')

    -- Draw the state text with appropriate color
    imgui.SameLine(0, 0)
    imgui.PushStyleColor(ImGuiCol.Text, unpack(curesStateColor))
    imgui.PushID("cures_button_save")
    if imgui.Button(curesStateText[curesButtonState]) then
        UseCures = (UseCures + 1) % 3
        if UseCures == 1 then
            mq.cmdf("%s usecures on", AllIncludingSelfBind)
            mq.cmdf("%s MemCureAll on", AllIncludingSelfBind)
            mq.cmdf("%s MemGroupCureAll on", AllIncludingSelfBind)
            print("Set Cures to ON")
        elseif UseCures == 2 then
            mq.cmdf("%s usecures off", AllIncludingSelfBind)
            mq.cmdf("%s MemCureAll off", AllIncludingSelfBind)
            mq.cmdf("%s MemGroupCureAll off", AllIncludingSelfBind)
            print("Set Cures to OFF")
        end
    end
    if imgui.IsItemHovered() then
        imgui.BeginTooltip()
        imgui.PushStyleColor(ImGuiCol.Text, 1.0, 0.84, 0.0, 1.0) -- Gold color
        imgui.Text("Turns all curing On/Off")
        imgui.PopStyleColor()
        imgui.EndTooltip()
    end
    imgui.PopID()
    imgui.PopStyleColor()

    imgui.SameLine()

    -- AEHeals toggle
    local aehealsText = "AE(Heal): "
    local aehealsStateText = { "SET", "ON", "OFF" }
    local aehealsButtonState = UseAEHeals + 1

    -- Set text color based on state
    local aehealsStateColor
    if UseAEHeals == 0 then
        aehealsStateColor = { 0.5, 0.5, 0.5, 1.0 } -- Grey for SET
    elseif UseAEHeals == 1 then
        aehealsStateColor = { 0.0, 1.0, 0.0, 1.0 } -- Green for ON
    else
        aehealsStateColor = { 1.0, 0.0, 0.0, 1.0 } -- Red for OFF
    end

    -- Draw "AEHeals:" in gold
    imgui.PushStyleColor(ImGuiCol.Text, 1.0, 0.84, 0.0, 1.0) -- Gold color
    imgui.Text(aehealsText)
    imgui.PopStyleColor()

    -- Draw the state text with appropriate color
    imgui.SameLine(0, 0)
    imgui.PushStyleColor(ImGuiCol.Text, unpack(aehealsStateColor))
    imgui.PushID("aeheals_button")
    if imgui.Button(aehealsStateText[aehealsButtonState]) then
        UseAEHeals = (UseAEHeals + 1) % 3
        -- For AEHeals commands, we'll use /dga or /dge directly
        local bindPrefix = applytoallChecked and "/dga" or "/dge"
        if UseAEHeals == 1 then
            mq.cmdf("%s UseSquall on", AllIncludingSelfBind)
            mq.cmdf("%s UseSplash on", AllIncludingSelfBind)
            mq.cmdf("%s MemSplash on", AllIncludingSelfBind)
            mq.cmdf("%s UseWardAA on", AllIncludingSelfBind)
            mq.cmdf("%s UseNaturesBoon on", AllIncludingSelfBind)
            -- Add usealliance on for priests only (DRU, CLR, SHM)
            mq.cmdf("%s /docommand /clr usealliance on", bindPrefix)
            mq.cmdf("%s /docommand /shm usealliance on", bindPrefix)
            mq.cmdf("%s /docommand /dru usealliance on", bindPrefix)
            print("Set AEHeals to ON")
        elseif UseAEHeals == 2 then
            mq.cmdf("%s UseSquall off", AllIncludingSelfBind)
            mq.cmdf("%s UseSplash off", AllIncludingSelfBind)
            mq.cmdf("%s MemSplash off", AllIncludingSelfBind)
            mq.cmdf("%s UseWardAA off", AllIncludingSelfBind)
            mq.cmdf("%s UseNaturesBoon off", AllIncludingSelfBind)
            -- Add usealliance off for priests only (DRU, CLR, SHM)
            mq.cmdf("%s /docommand /clr usealliance off", bindPrefix)
            mq.cmdf("%s /docommand /shm usealliance off", bindPrefix)
            mq.cmdf("%s /docommand /dru usealliance off", bindPrefix)
            print("Set AEHeals to OFF")
        end
    end
    if imgui.IsItemHovered() then
        imgui.BeginTooltip()
        imgui.PushStyleColor(ImGuiCol.Text, 1.0, 0.84, 0.0, 1.0) -- Gold color
        imgui.Text("Turns all AE Healing abilities On/Off")
        imgui.PopStyleColor()
        imgui.EndTooltip()
    end
    imgui.PopID()
    imgui.PopStyleColor()

    imgui.SameLine()

    -- AE toggle
    local aeText = "AE(DMG): "
    local aeStateText = { "SET", "ON", "OFF" }
    local aeButtonState = UseAoE + 1

    -- Set text color based on state
    local aeStateColor
    if UseAoE == 0 then
        aeStateColor = { 0.5, 0.5, 0.5, 1.0 } -- Grey for SET
    elseif UseAoE == 1 then
        aeStateColor = { 0.0, 1.0, 0.0, 1.0 } -- Green for ON
    else
        aeStateColor = { 1.0, 0.0, 0.0, 1.0 } -- Red for OFF
    end

    -- Draw "AE:" in gold
    imgui.PushStyleColor(ImGuiCol.Text, 1.0, 0.84, 0.0, 1.0) -- Gold color
    imgui.Text(aeText)
    imgui.PopStyleColor()

    -- Draw the state text with appropriate color
    imgui.SameLine(0, 0)
    imgui.PushStyleColor(ImGuiCol.Text, unpack(aeStateColor))
    imgui.PushID("ae_button")
    if imgui.Button(aeStateText[aeButtonState]) then
        UseAoE = (UseAoE + 1) % 3
        if UseAoE == 1 then
            mq.cmd("/noparse /dga /docommand /${Me.Class.ShortName} UseAoE on")
            mq.cmd("/noparse /dga /docommand /${Me.Class.ShortName} AoECount 2")
            mq.cmd("/noparse /dga /docommand /${Me.Class.ShortName} UseDevAssault on")
            mq.cmd("/noparse /dga /docommand /${Me.Class.ShortName} UseDestructive on")
            mq.cmd("/noparse /dga /docommand /${Me.Class.ShortName} UseInsidious on")
            mq.cmd(
                "/noparse /dga /if (${Me.Class.ShortName.Equal[SHM]} && ${Me.AltAbility[Languid Bite: Disabled].ID}) /alt act 861")
            print("Set AE to ON")
        elseif UseAoE == 2 then
            mq.cmd("/noparse /dga /docommand /${Me.Class.ShortName} UseAoE off")
            mq.cmd("/noparse /dga /docommand /${Me.Class.ShortName} AoECount 99")
            mq.cmd("/noparse /dga /docommand /${Me.Class.ShortName} UseDevAssault off")
            mq.cmd("/noparse /dga /docommand /${Me.Class.ShortName} UseDestructive off")
            mq.cmd("/noparse /dga /docommand /${Me.Class.ShortName} UseInsidious off")
            mq.cmd(
                "/noparse /dga /if (${Me.Class.ShortName.Equal[SHM]} && ${Me.AltAbility[Languid Bite: Enabled].ID}) /alt act 861")
            print("Set AE to OFF")
        end
    end
    if imgui.IsItemHovered() then
        imgui.BeginTooltip()
        imgui.PushStyleColor(ImGuiCol.Text, 1.0, 0.84, 0.0, 1.0) -- Gold color
        imgui.Text("Turns all AoE damaging abilities On/Off")
        imgui.PopStyleColor()
        imgui.EndTooltip()
    end
    imgui.PopID()
    imgui.PopStyleColor()

    local allianceText = "Alliance: "
    local allianceStateText = { "SET", "ON", "OFF" }
    local allianceButtonState = UseAlliance + 1

    -- Set text color based on state
    local allianceStateColor
    if UseAlliance == 0 then
        allianceStateColor = { 0.5, 0.5, 0.5, 1.0 } -- Grey for SET
    elseif UseAlliance == 1 then
        allianceStateColor = { 0.0, 1.0, 0.0, 1.0 } -- Green for ON
    else
        allianceStateColor = { 1.0, 0.0, 0.0, 1.0 } -- Red for OFF
    end

    -- Draw "Alliance:" in gold
    imgui.PushStyleColor(ImGuiCol.Text, 1.0, 0.84, 0.0, 1.0) -- Gold color
    imgui.Text(allianceText)
    imgui.PopStyleColor()
    drawCWTNPeerTooltip('UseAlliance', 'UseAlliance')

    -- Draw the state text with appropriate color
    imgui.SameLine(0, 0)
    imgui.PushStyleColor(ImGuiCol.Text, unpack(allianceStateColor))
    imgui.PushID("alliance_button")
    if imgui.Button(allianceStateText[allianceButtonState]) then
        UseAlliance = (UseAlliance + 1) % 3
        if UseAlliance == 1 then
            mq.cmdf("%s usealliance on", getCWTNBind())
            mq.cmdf("%s forcealliance on", getCWTNBind())
            print("Set Alliance to ON")
        elseif UseAlliance == 2 then
            mq.cmdf("%s usealliance off", getCWTNBind())
            mq.cmdf("%s forcealliance off", getCWTNBind())
            print("Set Alliance to OFF")
        end
    end
    imgui.PopID()
    imgui.PopStyleColor()

    imgui.SameLine()
    local meleeText = "Melee: "
    local meleeStateText = { "SET", "ALL", "PRIESTS", "CASTERS", "OFF" }
    local meleeButtonState = UseMelee + 1

    -- Set text color based on state
    local meleeStateColor
    if UseMelee == 0 then
        meleeStateColor = { 0.5, 0.5, 0.5, 1.0 } -- Grey for SET
    elseif UseMelee == 4 then
        meleeStateColor = { 1.0, 0.0, 0.0, 1.0 } -- Red for OFF
    else
        meleeStateColor = { 0.0, 1.0, 0.0, 1.0 } -- Green for other states
    end

    -- Draw "Melee:" in gold
    imgui.PushStyleColor(ImGuiCol.Text, 1.0, 0.84, 0.0, 1.0) -- Gold color
    imgui.Text(meleeText)
    imgui.PopStyleColor()
    drawCWTNPeerTooltip('UseMelee', 'UseMelee')

    -- Draw the state text with appropriate color
    imgui.SameLine(0, 0)         -- No spacing between text elements
    imgui.PushStyleColor(ImGuiCol.Text, unpack(meleeStateColor))
    imgui.PushID("melee_button") -- Add this line
    if imgui.Button(meleeStateText[meleeButtonState]) then
        UseMelee = (UseMelee + 1) % 5
        -- For UseMelee commands, we'll use /dga or /dge directly
        local bindPrefix = applytoallChecked and "/dga" or "/dge"
        if UseMelee == 1 then -- All ON
            mq.cmdf("%s usemelee on", getCWTNBind())
            print("Set Melee to ON for all")
        elseif UseMelee == 2 then -- Priests Only
            -- Turn on for priests
            mq.cmdf("%s /docommand /clr usemelee on", bindPrefix)
            mq.cmdf("%s /docommand /shm usemelee on", bindPrefix)
            mq.cmdf("%s /docommand /dru usemelee on", bindPrefix)
            -- Turn off for casters
            mq.cmdf("%s /docommand /enc usemelee off", bindPrefix)
            mq.cmdf("%s /docommand /nec usemelee off", bindPrefix)
            mq.cmdf("%s /docommand /wiz usemelee off", bindPrefix)
            mq.cmdf("%s /docommand /mag usemelee off", bindPrefix)
            print("Set Melee ON for priests only")
        elseif UseMelee == 3 then -- Casters Only
            -- Turn on for casters
            mq.cmdf("%s /docommand /enc usemelee on", bindPrefix)
            mq.cmdf("%s /docommand /nec usemelee on", bindPrefix)
            mq.cmdf("%s /docommand /wiz usemelee on", bindPrefix)
            mq.cmdf("%s /docommand /mag usemelee on", bindPrefix)
            -- Turn off for priests
            mq.cmdf("%s /docommand /clr usemelee off", bindPrefix)
            mq.cmdf("%s /docommand /shm usemelee off", bindPrefix)
            mq.cmdf("%s /docommand /dru usemelee off", bindPrefix)
            print("Set Melee ON for casters only")
        elseif UseMelee == 4 then -- All OFF
            mq.cmdf("%s usemelee off", getCWTNBind())
            print("Set Melee to OFF for all")
        end
    end
    imgui.PopID()
    imgui.PopStyleColor()

    imgui.SameLine()
    local dsText = "DS: "
    local dsStateText = { "SET", "ON", "OFF" }
    local dsButtonState = UseDS + 1

    -- Set text color based on state
    local dsStateColor
    if UseDS == 0 then
        dsStateColor = { 0.5, 0.5, 0.5, 1.0 } -- Grey for SET
    elseif UseDS == 1 then
        dsStateColor = { 0.0, 1.0, 0.0, 1.0 } -- Green for ON
    else
        dsStateColor = { 1.0, 0.0, 0.0, 1.0 } -- Red for OFF
    end

    -- Draw "DS:" in gold
    imgui.PushStyleColor(ImGuiCol.Text, 1.0, 0.84, 0.0, 1.0) -- Gold color
    imgui.Text(dsText)
    imgui.PopStyleColor()

    -- Draw the state text with appropriate color
    imgui.SameLine(0, 0)
    imgui.PushStyleColor(ImGuiCol.Text, unpack(dsStateColor))
    imgui.PushID("ds_button")
    if imgui.Button(dsStateText[dsButtonState]) then
        UseDS = (UseDS + 1) % 3
        if UseDS == 1 then
            mq.cmd("/multiline ; /dga /blockspell remove me 71723 ; /dga /blockspell remove me 72608 ; /dga /blockspell remove me 71603 ; /dga /blockspell remove me 71401 ; /dga /blockspell remove me 16588 ; /dga /blockspell remove me 71464 ; /dga /blockspell remove me 72630")
            print("Set DS to ON")
            mq.cmd("/noparse /dga /docommand /${Me.Class.ShortName} UseDS On")
            --mq.cmd("/noparse /dga /docommand /${Me.Class.ShortName} UseVeilDS On")
            mq.cmd("/noparse /dga /docommand /${Me.Class.ShortName} UseSkinDS On")
        elseif UseDS == 2 then
            mq.cmd("/multiline ; /dga /blockspell add me 71723 ; /dga /blockspell add me 72608 ; /dga /blockspell add me 71603 ; /dga /blockspell add me 71401 ; /dga /blockspell add me 16588 ; /dga /blockspell add me 71464 ; /dga /blockspell add me 72630")
            print("Set DS to OFF")
            mq.cmd("/noparse /dga /docommand /${Me.Class.ShortName} UseDS Off")
            mq.cmd("/noparse /dga /docommand /${Me.Class.ShortName} UseVeilDS Off")
            mq.cmd("/noparse /dga /docommand /${Me.Class.ShortName} UseSkinDS Off")
        end
    end
    if imgui.IsItemHovered() then
        imgui.BeginTooltip()
        imgui.PushStyleColor(ImGuiCol.Text, 1.0, 0.84, 0.0, 1.0) -- Gold color
        imgui.Text("Blocks all DS and turns off UseDS in plugins")
        imgui.PopStyleColor()
        imgui.EndTooltip()
    end
    imgui.PopID()
    imgui.PopStyleColor()

    imgui.SameLine()
    imgui.SetCursorPosX(imgui.GetCursorPosX() + 5)
    -- Store the current state
    local newState = applytoallChecked
    -- Update the checkbox and get the new state
    newState = imgui.Checkbox("Self##cwtnall", newState)

    -- Only update and print if the state changed
    if newState ~= applytoallChecked then
        applytoallChecked = newState
        print(applytoallChecked and "Including current character in CWTN commands" or
            "Excluding current character from CWTN commands")
    end

    if imgui.IsItemHovered() then
        imgui.BeginTooltip()
        imgui.Text("Check to include yourself in CWTN commands")
        imgui.EndTooltip()
    end

    -- Collapsible section for quick actions at the bottom
    imgui.Separator()
    local arrowText = topSectionCollapsed and "+" or "-"
    if imgui.Button(arrowText, 18, 18) then
        topSectionCollapsed = not topSectionCollapsed
        saveQuickActionsState() -- Save the new state to file
    end
    imgui.SameLine(0, 5)
    imgui.Text("Quick Actions")

    if not topSectionCollapsed then
        local topButtons = {
        { label = "BON",  command = "BurnAlways ON",  tooltip = "BurnAlways ON" },
        { label = "BOFF", command = "BurnAlways OFF", tooltip = "BurnAlways OFF" },
        { label = "CHA",  command = "mode chase",     tooltip = "Chase mode" },
        { label = "ASS",  command = "mode assist",    tooltip = "Assist mode" },
        { label = "PON",  command = "pause ON",       tooltip = "Pause ON" },
        { label = "POFF", command = "pause OFF",      tooltip = "Pause OFF" },
    }

    -- StyleVar indices (ImGuiStyleVar enum)
    local STYLEVAR_FramePadding = 5

    imgui.PushStyleVar(STYLEVAR_FramePadding, 1, 1)

    for _, btn in ipairs(topButtons) do
        imgui.PushID("top_" .. btn.label)
        if imgui.Button(btn.label, 38, 25) then
            if btn.label == "BOFF" then
                mq.cmdf("%s %s", AllIncludingSelfBind, btn.command)
                mq.cmdf("%s %s", AllIncludingSelfBind, "BurnAllNamed OFF")
                print("Issued BurnAlways OFF and BurnAllNamed OFF")
            else
                mq.cmdf("%s %s", AllIncludingSelfBind, btn.command)
                print("Issued " .. btn.command)
            end
        end
        if imgui.IsItemHovered() then
            imgui.BeginTooltip()
            imgui.Text(btn.tooltip)
            imgui.EndTooltip()
        end
        imgui.PopID()
        imgui.SameLine()
    end

    imgui.PopStyleVar()
    imgui.NewLine()

    if imgui.Button("D-Glyph") then
        mq.cmdf("%s /alt act 5105", getCWTNBind())
        mq.cmdf("%s /alt buy 5105", getCWTNBind())
    end
    if imgui.IsItemHovered() then
        imgui.BeginTooltip()
        imgui.Text("Uses Dragon Scale Glyph on all characters but the one you are on now.")
        imgui.EndTooltip()
    end

    imgui.SameLine()

    if imgui.Button("P-Glyph") then
        mq.cmdf("%s /alt act 5305", getCWTNBind())
        mq.cmdf("%s /alt buy 5305", getCWTNBind())
    end
    if imgui.IsItemHovered() then
        imgui.BeginTooltip()
        imgui.Text("Uses Power/DPS Glyph on all characters but the one you are on now.")
        imgui.EndTooltip()
    end

    imgui.NewLine()

    imgui.PushStyleColor(ImGuiCol.Text, 0.0, 8.85, 0.0, 1.0) -- Lime green text
    imgui.Text("Caster Only:")
    imgui.PopStyleColor()
    imgui.SameLine()

    if imgui.Button("BON") then
        local bindPrefix = applytoallChecked and "/dga" or "/dge"
        mq.cmdf("%s /multiline ; /docommand /enc burnalways on; /docommand /nec burnalways on; /docommand /wiz burnalways on; /docommand /mag burnalways on; /docommand /dru burnalways on", bindPrefix)
    end
    if imgui.IsItemHovered() then
        imgui.BeginTooltip()
        imgui.Text("Turns burnalways ON for casters (enc, nec, wiz, mag, dru)")
        imgui.EndTooltip()
    end

    imgui.SameLine()

    if imgui.Button("BOFF") then
        local bindPrefix = applytoallChecked and "/dga" or "/dge"
        mq.cmdf("%s /multiline ; /docommand /enc burnalways off; /docommand /nec burnalways off; /docommand /wiz burnalways off; /docommand /mag burnalways off; /docommand /dru burnalways off", bindPrefix)
    end
    if imgui.IsItemHovered() then
        imgui.BeginTooltip()
        imgui.Text("Turns burnalways OFF for casters (enc, nec, wiz, mag, dru)")
        imgui.EndTooltip()
    end

    imgui.SameLine()

    if imgui.Button("CHA") then
        local bindPrefix = applytoallChecked and "/dga" or "/dge"
        mq.cmdf("%s /multiline ; /docommand /enc mode chase; /docommand /nec mode chase; /docommand /wiz mode chase; /docommand /mag mode chase; /docommand /dru mode chase", bindPrefix)
    end
    if imgui.IsItemHovered() then
        imgui.BeginTooltip()
        imgui.Text("Turns chase ON for casters (enc, nec, wiz, mag, dru)")
        imgui.EndTooltip()
    end

    imgui.SameLine()

    if imgui.Button("ASS") then
        local bindPrefix = applytoallChecked and "/dga" or "/dge"
        mq.cmdf("%s /multiline ; /docommand /enc mode assist; /docommand /nec mode assist; /docommand /wiz mode assist; /docommand /mag mode assist; /docommand /dru mode assist", bindPrefix)
    end
    if imgui.IsItemHovered() then
        imgui.BeginTooltip()
        imgui.Text("Turns assist ON for casters (enc, nec, wiz, mag, dru)")
        imgui.EndTooltip()
    end

    end

    -- Reset to single-column layout
end



-- Header (title bar) buttons: DanNet controls that affect all other toons.
-- Drawn between the collapse arrow and the "Raid Prep" title text.
local function drawHeaderControlButtons()
    local frameH = imgui.GetFrameHeight()
    local btnW = 20
    local btnH = math.max(14, frameH - 4)
    local gap = 2
    local totalW = btnW * 4 + gap * 3

    local winX, winY = imgui.GetWindowPos()
    local winW = imgui.GetWindowWidth()
    local alignX, padX = 0, 8
    local ok, styleAlignX, stylePadX = pcall(function()
        local style = imgui.GetStyle()
        return (style.WindowTitleAlign and style.WindowTitleAlign.x) or 0,
               (style.WindowPadding and style.WindowPadding.x) or 8
    end)
    if ok then alignX, padX = styleAlignX, stylePadX end

    local titleW = imgui.CalcTextSize('Raid Prep') or 80
    local arrowX = padX + frameH + 2
    local titleStartX
    if alignX > 0.1 then
        titleStartX = (winW - titleW) * 0.5 -- centered title
    else
        titleStartX = arrowX + 6 -- left-aligned title sits right after the arrow
    end

    local startX
    if titleStartX - arrowX >= totalW + 4 then
        startX = arrowX + 2 -- preferred: between arrow and title
    else
        startX = winW - frameH - 8 - totalW -- fallback: right side of header
    end
    if startX < arrowX then startX = arrowX end

    local y = math.max(1, (frameH - btnH) * 0.5)
    imgui.SetCursorPos(startX, y)

    -- ImGui clips window contents to the area below the title bar. Temporarily
    -- replace the clip rect with the header strip so these widgets draw and accept clicks.
    imgui.PushClipRect(winX, winY, winX + winW, winY + frameH + 4, false)

    local drawList = imgui.GetWindowDrawList()

    local function headerIconButton(id, kind, r, g, b, cmd, tooltip)
        imgui.PushID(id)
        local clicked = imgui.InvisibleButton('##icon', btnW, btnH)
        local minX, minY = imgui.GetItemRectMin()
        local maxX, maxY = imgui.GetItemRectMax()
        local cx, cy = (minX + maxX) * 0.5, (minY + maxY) * 0.5
        local hovered = imgui.IsItemHovered()
        local active = imgui.IsItemActive()

        local iconCol = imgui.GetColorU32(r, g, b, hovered and 1.0 or 0.85)
        local bgAlpha = active and 0.55 or (hovered and 0.32 or 0.0)
        if bgAlpha > 0 then
            drawList:AddRectFilled(ImVec2(minX, minY), ImVec2(maxX, maxY), imgui.GetColorU32(r, g, b, bgAlpha), 3)
        end
        drawList:AddRect(ImVec2(minX + 0.5, minY + 0.5), ImVec2(maxX - 0.5, maxY - 0.5),
            imgui.GetColorU32(r, g, b, hovered and 0.9 or 0.3), 3, 0, 1.0)

        if kind == 'play' then
            -- Filled right-pointing triangle
            drawList:AddTriangleFilled(
                ImVec2(cx - 3.5, cy - 5), ImVec2(cx - 3.5, cy + 5), ImVec2(cx + 5, cy), iconCol)
        elseif kind == 'stop' then
            -- Filled stop square
            drawList:AddRectFilled(ImVec2(cx - 4.5, cy - 4.5), ImVec2(cx + 4.5, cy + 4.5), iconCol, 1.0)
        elseif kind == 'min' then
            -- Minimize dash
            drawList:AddRectFilled(ImVec2(cx - 5, cy + 1), ImVec2(cx + 5, cy + 3), iconCol)
        elseif kind == 'max' then
            -- Maximize outlined window
            drawList:AddRect(ImVec2(cx - 5, cy - 4.5), ImVec2(cx + 5, cy + 4.5), iconCol, 0, 0, 1.5)
        end

        if hovered then
            imgui.BeginTooltip()
            imgui.Text(tooltip)
            imgui.EndTooltip()
        end
        if clicked then
            mq.cmd(cmd)
        end
        imgui.PopID()
        imgui.SameLine(0, gap)
    end

    headerIconButton('rp_header_play', 'play', 0.0, 1.0, 0.2,
        '/squelch /dge /lua run raidprep',
        'Start raidprep on other characters (/dge /lua run raidprep)')
    headerIconButton('rp_header_stop', 'stop', 1.0, 0.2, 0.2,
        '/squelch /dge /lua stop raidprep',
        'Stop raidprep on other characters (/dge /lua stop raidprep)')
    headerIconButton('rp_header_min', 'min', 1.0, 0.84, 0.0,
        '/squelch /dge /raidprep minimize',
        'Minimize raidprep on other characters (/dge /raidprep minimize)')
    headerIconButton('rp_header_max', 'max', 1.0, 0.84, 0.0,
        '/squelch /dge /raidprep maximize',
        'Maximize raidprep on other characters (/dge /raidprep maximize)')

    imgui.PopClipRect()
end

-- Main ImGui draw function
local function drawGUI()
    if not openGUI then
        mq.exit()
        return
    end

    -- Store the number of styles we're pushing
    local stylePushCount = 0
    local function pushStyleColor(...)
        stylePushCount = stylePushCount + 1
        return imgui.PushStyleColor(...)
    end

    -- Set styling for window and title bar
    pushStyleColor(ImGuiCol.WindowBg, 0, 0, 0, 1)         -- Black background
    pushStyleColor(ImGuiCol.TitleBg, 0, 0, 0, 1)          -- Black title bar (inactive)
    pushStyleColor(ImGuiCol.TitleBgActive, 0, 0, 0, 1)    -- Black title bar (active)
    pushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold text

    -- Tab and button colors (dark grey)
    pushStyleColor(ImGuiCol.Tab, 0.2, 0.2, 0.2, 1)           -- Inactive tab background
    pushStyleColor(ImGuiCol.TabActive, 0.3, 0.3, 0.3, 1)     -- Active tab background
    pushStyleColor(ImGuiCol.TabHovered, 0.4, 0.4, 0.4, 1)    -- Hovered tab background
    pushStyleColor(ImGuiCol.Button, 0.2, 0.2, 0.2, 1)        -- Button background
    pushStyleColor(ImGuiCol.ButtonHovered, 0.3, 0.3, 0.3, 1) -- Button hovered
    pushStyleColor(ImGuiCol.ButtonActive, 0.4, 0.4, 0.4, 1)  -- Button active

    -- Combo box and dropdowns
    pushStyleColor(ImGuiCol.FrameBg, 0.2, 0.2, 0.2, 1)        -- Combo/Input background
    pushStyleColor(ImGuiCol.FrameBgHovered, 0.3, 0.3, 0.3, 1) -- Combo/Input hovered
    pushStyleColor(ImGuiCol.FrameBgActive, 0.4, 0.4, 0.4, 1)  -- Combo/Input active
    pushStyleColor(ImGuiCol.PopupBg, 0.15, 0.15, 0.15, 1)     -- Dropdown background

    -- Checkboxes and radio buttons
    pushStyleColor(ImGuiCol.CheckMark, 0.0, 8.85, 0.0, 1.0)     -- Changed to match command text green
    pushStyleColor(ImGuiCol.SliderGrab, 0.4, 0.4, 0.4, 1)       -- Slider grab
    pushStyleColor(ImGuiCol.SliderGrabActive, 0.5, 0.5, 0.5, 1) -- Slider grab active

    -- Headers and separators
    pushStyleColor(ImGuiCol.Header, 0.2, 0.2, 0.2, 1)        -- Header background
    pushStyleColor(ImGuiCol.HeaderHovered, 0.3, 0.3, 0.3, 1) -- Header hovered
    pushStyleColor(ImGuiCol.HeaderActive, 0.4, 0.4, 0.4, 1)  -- Header active
    pushStyleColor(ImGuiCol.Separator, 0.5, 0.5, 0.5, 0.5)   -- Separator color

    -- Add button rounding
    imgui.PushStyleVar(ImGuiStyleVar.FrameRounding, 6.0) -- Rounded corners for buttons

    -- Create window with default flags to keep the minimize button
    if collapseRequested ~= nil then
        imgui.SetNextWindowCollapsed(collapseRequested, ImGuiCond.Always)
        collapseRequested = nil
    end

    local windowOpen = openGUI
    local open, draw = imgui.Begin("Raid Prep", windowOpen)
    if not open then
        -- Window is being closed
        openGUI = false
        imgui.End()
        imgui.PopStyleVar() -- Pop the frame rounding style var
        -- Safe pop - try to pop up to the tracked count, but don't error if we run out
        for i = 1, stylePushCount do
            local success, err = pcall(imgui.PopStyleColor)
            if not success then
                -- We've run out of styles to pop, break out of loop
                break
            end
        end
        return
    end

    windowCollapsed = imgui.IsWindowCollapsed()
    isWindowMinimized = windowCollapsed

    -- Draw header control buttons over the title bar (allow overlap with drag area)
    local contentX, contentY = imgui.GetCursorPos()
    imgui.SetItemAllowOverlap()
    drawHeaderControlButtons()
    imgui.SetCursorPos(contentX, contentY)

    -- Store window height when not minimized
    if not isWindowMinimized then
        windowHeight = imgui.GetWindowHeight()
    end

    -- Only show content if not minimized/collapsed (header remains visible)
    if draw and not isWindowMinimized then
        -- Safely handle tabs
        if imgui.BeginTabBar("RaidPrepTabs") then
            -- Lua tab
            if imgui.BeginTabItem("lua") then
                local success, err = pcall(drawluaTab)
                if not success then
                    print("[ERROR] In lua tab: " .. tostring(err))
                end
                imgui.EndTabItem()
            end

            -- Class tab
            if imgui.BeginTabItem("Class") then
                local success, err = pcall(drawClassTab)
                if not success then
                    print("[ERROR] In Class tab: " .. tostring(err))
                end
                imgui.EndTabItem()
            end

            -- CWTN tab
            if imgui.BeginTabItem("CWTN") then
                local success, err = pcall(drawCWTNTab)
                if not success then
                    print("[ERROR] In CWTN tab: " .. tostring(err))
                end
                imgui.EndTabItem()
            end

            -- Clickies tab
            if imgui.BeginTabItem("Clickies") then
                local success, err = pcall(addclickyUI.drawClickiesTab, applytoallChecked, AllIncludingSelfBind, AllButSelfBind)
                if not success then
                    print("[ERROR] In Clickies tab: " .. tostring(err))
                end
                imgui.EndTabItem()
            end

            -- Buffs tab
            if imgui.BeginTabItem("Buffs") then
                local success, err = pcall(buffUI.drawBuffsTab)
                if not success then
                    print("[ERROR] In Buffs tab: " .. tostring(err))
                end
                imgui.EndTabItem()
            end

            -- Epics tab
            if imgui.BeginTabItem("Epics") then
                local success, err = pcall(epicsUI.drawEpicsTab)
                if not success then
                    print("[ERROR] In Epics tab: " .. tostring(err))
                end
                imgui.EndTabItem()
            end

            -- Add help button after the last tab
            imgui.SameLine()
            imgui.SetCursorPosX(imgui.GetCursorPosX() + imgui.GetContentRegionAvail() - 20) -- Position at far right
            imgui.PushStyleColor(ImGuiCol.Text, 1.0, 1.0, 0.0, 1.0)                         -- Yellow text
            imgui.Text("?")
            imgui.PopStyleColor()

            if imgui.IsItemHovered() then
                imgui.PushStyleVar(ImGuiStyleVar.WindowPadding, 1, 1) -- Add padding
                imgui.BeginTooltip()
                imgui.Text("--- Raid Prep Help ---")
                imgui.Separator()
                imgui.BulletText("Burn On/Off and AE On/Off uses /dga : All characters")
                imgui.BulletText("All other commands uses /dge : All characters except you")
                imgui.BulletText("Click the Self button to use /dga for all commands.")
                imgui.EndTooltip()
                imgui.PopStyleVar()
            end
        end
        imgui.EndTabBar()
    end

    imgui.End()

    -- Clean up styles
    imgui.PopStyleVar() -- Pop the frame rounding style var
    -- Safe pop - try to pop up to the tracked count, but don't error if we run out
    for i = 1, stylePushCount do
        local success, err = pcall(imgui.PopStyleColor)
        if not success then
            -- We've run out of styles to pop, break out of loop
            break
        end
    end

    -- Check if window was closed
    if not windowOpen then
        openGUI = false
    end
end

mq.imgui.init("RaidPrepUI", drawGUI)

local lastAnnounce = 0
local lastCleanup = 0
local lastProcessCleanups = 0
while true do
    local now = os.time()

    -- Process pending casts every 100ms
    if buffUI.processCasts then
        buffUI.processCasts()
    end

    -- Monitor buffs and auto-request when they drop every 100ms
    if buffUI.monitorBuffs then
        buffUI.monitorBuffs()
    end

    -- Check spell loading completion every 100ms
    if buffUI.checkSpellLoading then
        buffUI.checkSpellLoading()
    end

    -- Process buff UI cleanups every 100ms
    if now - lastProcessCleanups >= 0.1 then
        if buffUI.processCleanups then
            buffUI.processCleanups()
        end
        lastProcessCleanups = now
    end

    -- Update epics auto-use functionality
    epicsUI.updateEpics()

    -- Every 10 seconds, announce buffs
    if now - lastAnnounce >= 10 then
        if buffUI.announceBuffs then
            buffUI.announceBuffs()
        end
        lastAnnounce = now
    end

    -- Every 3 seconds, announce our CWTN TLO state for hover tooltips
    if now - lastCwtnStateAnnounce >= 3 then
        if not cwtnStateActor then
            initCWTNStateActor()
        end
        announceCWTNState()
        lastCwtnStateAnnounce = now
    end

    -- Every 5 seconds, clean up stale entries
    if now - lastCleanup >= 5 then
        if buffUI.cleanupStaleEntries then
            buffUI.cleanupStaleEntries()
        end
        cleanupCWTNPeerStates()
        lastCleanup = now
    end

    -- Process events and add a small delay
    mq.doevents()
    mq.delay(100) -- Check every 100ms
end
