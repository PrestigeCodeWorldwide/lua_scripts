local mq = require 'mq'
require 'ImGui'
local bit = require 'bit'
local Open, ShowUI = true, true
local BL = require("biggerlib")
local zoneData = require("Hunterhood.zone_data").create(mq)
local ph_list = require 'Hunterhood.ph_list'
local currentNavTarget = nil
local useInvis = true
local zoneMap = zoneData.zoneMap
local zone_lists = zoneData.zone_lists
local combo_items = zoneData.combo_items
local getZoneDisplayName = zoneData.getZoneDisplayName
local myAch = mq.TLO.Achievement
local helpers = require("Hunterhood.helpers").new(myAch) -- Pass myAch to helpers
local navCoroutine = nil
local navActive = false
local showOptionsWindow = false -- New options window state
local hoodControlsCollapsed = false -- Hide the toolbar above the Completed header when true
local hideUncheckedMobs = false -- Show only mobs that are checked for navigation
local pullRadius = 9999 -- State variable for pull radius (max range)
local zHighValue = 9999 -- State variable for Z-High (max range)
local zLowValue = -9999 -- State variable for Z-Low (max range)
local distanceSettingsEnabled = true -- Always enabled
local prioritizeNamedMobs = true -- Prioritize named mobs over placeholders when enabled
local customMatchCandidateLimit = 50 -- Cap path checks for very broad custom patterns
local checkGroupDistance = true -- Check if group members are within 120 feet before engaging
local autoResumeEnabled = true -- Auto resume navigation after 5 seconds if stopped before combat
local autoRemoveEnabled = false -- Auto uncheck named mobs whose achievement objective is already complete
local autoRemoveNextCheck = 0 -- Throttle timestamp for the Auto Remove check
local autoResumeTime = 0 -- Time when navigation stopped for auto resume
local wasNavActiveBeforeStop = false -- Track if navigation was active before stop
local stopButtonClicked = false -- Track if stop was clicked intentionally
local intentionalNavStop = false -- Track scripted /nav stops so they never auto-resume
local previousNavActive = false -- Track previous navActive state for movement detection
local previousMQNavActive = false -- Track previous MQ navigation active state
local referenceX = 0 -- Static reference X coordinate for drawing circle on map
local referenceY = 0 -- Static reference Y coordinate for drawing circle on map
local referenceZ = 0 -- Static reference Z coordinate for drawing circle on map

-- Panic detection variables
local panicEnabled = false
local panicSoundEnabled = false
local panicRange = 9999
local lastNonGuildCount = 0 -- Track previous count to detect changes
local panicTriggered = false -- Track if panic has been triggered this session
local panicCoroutine = nil -- Coroutine for panic invisibility logic

BL.info('HunterHood v2.44 loaded')
-- Play startup sound
--helpers.playSound("hood.wav")
-- Reset pull radius on script startup
mq.cmd('/maploc remove')

-- Panic invisibility state variables
local panicInvisAttempts = 0
local panicInvisNextAction = 0
local panicInvisActive = false
local panicInvisState = "casting" -- "casting" or "retrying"

-- Panic function - emergency stop when non-guild players detected
local function triggerPanic()
    if panicTriggered then return end -- Only trigger once per session

    printf("\arPANIC! Non-guild player detected - Stopping all navigation!")

    -- Immediate actions (can be done in ImGui thread)
    navActive = false
    wasNavActiveBeforeStop = false -- Disable auto resume on panic
    autoResumeTime = 0
    helpers.hideReferenceCircle() -- Clean up reference circle when stopping
    navCoroutine = nil
    mq.cmd("/nav stop")
    currentTarget = nil

    -- Start invisibility process using main loop timing
    if useInvis then
        panicInvisAttempts = 0
        panicInvisNextAction = os.clock() + 3.0 -- First cast in 3 seconds
        panicInvisActive = true
        panicInvisState = "casting"
        printf("\ayEnsuring group invisibility for safety...")
    end

    panicTriggered = true
    printf("\arPanic mode activated - Navigation stopped. Auto-disabling panic checkbox.")

    -- Automatically uncheck panic checkbox after triggering
    panicEnabled = false
end

-- Internal /nav stops are deliberate. Flag them so the auto-resume detector
-- does not mistake them for a movement interruption.
local function stopScriptNav()
    intentionalNavStop = true
    if mq.TLO.Navigation.Active() then
        mq.cmd("/nav stop")
    end
end

-- True once we've reached the nav target or entered combat. Auto-resume must
-- not fire here: re-issuing /nav would stomp the stick/face routine.
local function engagedWithNavTarget()
    if mq.TLO.Me.Combat() then return true end
    if currentNavTarget and currentNavTarget() and not currentNavTarget.Dead() then
        return (currentNavTarget.Distance3D() or math.huge) <= 60
    end
    return false
end

-- Function to handle navigation to targets
local function navigateToTargets(hoodAch, mobCheckboxes, nameMap)
    return coroutine.create(function()
        local phList = require("Hunterhood.ph_list")
        local currentZoneID = mq.TLO.Zone.ID()
        local currentTarget = nil
        local navComplete = true
        local engagedTarget = nil
        local lastStickTime = 0

        -- Keep the melee stick/facing maintained while engaged. This must run
        -- from the existing coroutine too, not only when a new coroutine is
        -- created, otherwise manually breaking nav can leave us turned away.
        local function maintainCombatPosition()
            local currentTime = os.clock()
            if not lastStickTime or (currentTime - lastStickTime) >= 2 then
                mq.cmd("/stick 10 moveback")
                if not helpers.FacingTarget() then
                    mq.cmd("/face fast")
                end
                lastStickTime = currentTime
            end
        end

        -- A current target stays selected if its live name matches a checked
        -- entry. Normal entries are exact; custom entries are substrings.
        local function targetMatchesCheckedMobs(targetSpawn, checkedMobs)
            if not targetSpawn or not targetSpawn() then return false end
            local targetName = targetSpawn.CleanName()
            if not targetName or targetName == '' then return false end

            for _, mob in ipairs(checkedMobs) do
                if mob.isCustom then
                    if helpers.spawnNameMatches(targetName, mob.name) then
                        return true
                    end
                elseif mob.name:lower() == targetName:lower() then
                    return true
                end
            end

            return false
        end

        while navActive do
            ::continue::
            -- Update zone ID each iteration in case of zone change
            currentZoneID = mq.TLO.Zone.ID()

            -- If we have an engaged target that's still valid, skip target
            -- selection but keep stick/facing maintained. Don't fight MQ nav
            -- while it is actively moving us.
            if engagedTarget and engagedTarget() and not engagedTarget.Dead() and
                mq.TLO.Me.Combat() and mq.TLO.Target.ID() == engagedTarget.ID() then
                if not mq.TLO.Navigation.Active() then
                    maintainCombatPosition()
                end
                coroutine.yield()
            else
                if not mq.TLO.Me.Combat() or
                    (mq.TLO.Target() and mq.TLO.Target.ID() ~= (engagedTarget and engagedTarget.ID() or 0)) then
                    engagedTarget = nil
                end

                local shouldContinue = false

                -- Check for non-PH mobs on extended target
                local hasAdd, addSpawn = helpers.hasNonPHTargets(phList, hoodAch, currentZoneID)
                if hasAdd and addSpawn and not mq.TLO.Me.Combat() then
                    -- Only engage a new add if we don't have a current target or it's dead
                    if not currentTarget or not currentTarget() or currentTarget.Dead() then
                        printf("\arAdd detected: \ay%s\ar - Engaging", addSpawn.CleanName())
                        -- Only stop navigation if we're actually navigating
                        stopScriptNav()
                        helpers.breakInvisForAdd()
                        mq.cmdf("/target id %d", addSpawn.ID())
                        currentTarget = addSpawn
                        engagedTarget = addSpawn
                        navComplete = false
                        -- Skip PH checks and go straight to combat
                        goto combat
                    end
                end

                if not shouldContinue and navComplete and not hasAdd then
                    local closestSpawn = nil
                    local closestDistance = math.huge
                    local checkedMobs = {}

                    -- Build list of currently checked mobs
                    for _, spawn in ipairs(hoodAch.Spawns) do
                        if mobCheckboxes[spawn.name] then
                            table.insert(checkedMobs, spawn)
                        end
                    end

                    -- If no mobs are checked, stop navigation
                    if #checkedMobs == 0 then
                        printf("\ayNo mobs selected - stopping navigation")
                        navActive = false
                        wasNavActiveBeforeStop = false -- Disable auto resume when no mobs selected
                        autoResumeTime = 0
                        return
                    end

                    -- If current target is no longer checked, clear it
                    if currentTarget and not targetMatchesCheckedMobs(currentTarget, checkedMobs) then
                        currentTarget = nil
                    end

                    if #checkedMobs > 0 then
                    -- First collect all valid candidates within reference point range
                    local validCandidates = {}
                    local seenCandidates = {}
                    local totalChecked = 0

                    local function considerCandidate(candidateSpawn, isNamedCandidate)
                        if not candidateSpawn or not candidateSpawn() or candidateSpawn.Dead() then
                            return
                        end

                        local candidateID = candidateSpawn.ID()
                        if not candidateID or candidateID <= 0 or seenCandidates[candidateID] then
                            return
                        end

                        if distanceSettingsEnabled then
                            local refDistance2D = helpers.distanceFromReference2D(candidateID, referenceX, referenceY)
                            if refDistance2D > pullRadius then return end

                            local zInRange = helpers.checkZDistance(candidateID, zHighValue, zLowValue, referenceZ)
                            if not zInRange then return end
                        end

                        if not helpers.hasValidPath(candidateSpawn) then return end

                        seenCandidates[candidateID] = true
                        table.insert(validCandidates, { spawn = candidateSpawn, isNamed = isNamedCandidate })
                    end

                    -- Collect all valid spawns (both named and placeholders) within reference range
                    for _, mob in ipairs(checkedMobs) do
                        if mob.isCustom then
                            -- Custom entries match every live NPC containing the
                            -- pattern. They are intentionally never given a PH list.
                            local matches = helpers.findMatchingSpawns(mob.name, currentZoneID)
                            totalChecked = totalChecked + #matches

                            -- Guard against very broad patterns (for example "a")
                            -- turning into hundreds of path checks per tick. Keep
                            -- the nearest matches, which is what selection uses.
                            local matchCount = #matches
                            if matchCount > customMatchCandidateLimit then
                                table.sort(matches, function(a, b)
                                    return (a.Distance3D() or math.huge) < (b.Distance3D() or math.huge)
                                end)
                                matchCount = customMatchCandidateLimit
                            end
                            for i = 1, matchCount do
                                considerCandidate(matches[i], true)
                            end
                        else
                            -- Normal achievement entries keep exact-name matching.
                            local spawnID = helpers.findSpawn(mob.name, nameMap)
                            totalChecked = totalChecked + 1
                            if spawnID ~= nil and spawnID > 0 then
                                considerCandidate(mq.TLO.Spawn(spawnID), true)
                            end

                            -- Check placeholders for this mob
                            local placeholders = phList.getPlaceholders(mob.name, currentZoneID)
                            if placeholders and type(placeholders) == "table" then
                                for _, phName in ipairs(placeholders) do
                                    local phID = helpers.findSpawn(phName, nameMap)
                                    totalChecked = totalChecked + 1
                                    if phID ~= nil and phID > 0 then
                                        considerCandidate(mq.TLO.Spawn(phID), false)
                                    end
                                end
                            end
                        end
                    end

                    -- Now select the closest spawn to PLAYER from the valid candidates
                    if prioritizeNamedMobs then
                        -- First try to find closest named mob
                        local closestNamedSpawn = nil
                        local closestNamedDistance = math.huge

                        for _, candidate in ipairs(validCandidates) do
                            if candidate.isNamed then
                                local playerDistance = candidate.spawn.Distance3D() or math.huge
                                if playerDistance < closestNamedDistance then
                                    closestNamedDistance = playerDistance
                                    closestNamedSpawn = candidate.spawn
                                end
                            end
                        end

                        closestSpawn = closestNamedSpawn

                        -- If no named found, find closest placeholder
                        if not closestSpawn then
                            local closestPHDistance = math.huge
                            for _, candidate in ipairs(validCandidates) do
                                if not candidate.isNamed then
                                    local playerDistance = candidate.spawn.Distance3D() or math.huge
                                    if playerDistance < closestPHDistance then
                                        closestPHDistance = playerDistance
                                        closestSpawn = candidate.spawn
                                    end
                                end
                            end
                        end
                    else
                        -- Find closest spawn to player regardless of type
                        local closestPlayerDistance = math.huge
                        for _, candidate in ipairs(validCandidates) do
                            local playerDistance = candidate.spawn.Distance3D() or math.huge
                            if playerDistance < closestPlayerDistance then
                                closestPlayerDistance = playerDistance
                                closestSpawn = candidate.spawn
                            end
                        end
                    end

                        if closestSpawn and (not engagedTarget or not mq.TLO.Me.Combat()) then
                            -- Add a small delay to ensure the mob is fully dead and removed from xtarget
                            for i = 1, 5 do -- 5 ticks delay (0.5s)
                                if not navActive then break end
                                -- Check for adds during the delay
                                local hasAdd, addSpawn = helpers.hasNonPHTargets(phList, hoodAch, currentZoneID)
                                if hasAdd and addSpawn and (not engagedTarget or engagedTarget.ID() ~= addSpawn.ID()) then
                                    printf("\arAdd detected: \ay%s\ar - Engaging", addSpawn.CleanName())
                                    stopScriptNav()
                                    helpers.breakInvisForAdd()
                                    mq.cmdf("/target id %d", addSpawn.ID())
                                    currentTarget = addSpawn
                                    engagedTarget = addSpawn
                                    navComplete = false
                                    goto combat
                                end
                                coroutine.yield()
                            end

                            -- Skip invis check if target is within 100 units
                            local targetDistance = closestSpawn.Distance3D() or 0
                            if targetDistance > 100 then
                                -- Make sure everyone in the group is invis before proceeding
                                local needsInvis = true
                                local attempts = 0
                                while needsInvis and attempts < 5 do -- Try up to 5 times
                                    if helpers.groupNeedsInvis() then
                                        printf("\ayGroup needs invisibility - casting... (Attempt %d/5)", attempts + 1)
                                        helpers.castGroupInvisibility()
                                        -- Wait for cast to complete
                                        for i = 1, 10 do
                                            if not navActive then break end
                                            coroutine.yield()
                                        end
                                        -- Check if we're still visible after casting
                                        if not helpers.groupNeedsInvis() then
                                            needsInvis = false
                                            printf("\ayGroup is now invisible, proceeding to next target")
                                        end
                                    else
                                        needsInvis = false
                                    end
                                    attempts = attempts + 1
                                    if needsInvis then
                                        -- Small delay before retry
                                        for i = 1, 40 do -- 4 second delay between attempts
                                            if not navActive then break end
                                            coroutine.yield()
                                        end
                                    end
                                end

                                if needsInvis then
                                    printf("\arFailed to ensure group is invisible after 5 attempts, proceeding anyway")
                                end
                            else
                                printf("\ayTarget is within 100 units (%.1f), skipping invisibility check",
                                    targetDistance)
                            end

                            currentNavTarget = closestSpawn
                            printf("\ayNavigating to \ag%s\ay (%.1f away)",
                                closestSpawn.CleanName(),
                                closestSpawn.Distance3D() or 0)
                            mq.cmdf("/nav id %d log=error", closestSpawn.ID())
                            currentTarget = closestSpawn
                            engagedTarget = closestSpawn
                            navComplete = false

                            -- Check invisibility frequently while navigating
                            local lastInvisCheck = os.clock()
                            while not navComplete and mq.TLO.Navigation.Active() do
                                -- Check for adds and invisibility every 0.3 seconds for faster response
                                if os.clock() - lastInvisCheck >= 0.3 then
                                    -- First check for adds on extended target
                                    local hasAdd, addSpawn = helpers.hasNonPHTargets(phList, hoodAch, currentZoneID)
                                    if hasAdd and addSpawn and (not engagedTarget or engagedTarget.ID() ~= addSpawn.ID()) then
                                        printf("\arAdd detected during navigation: \ay%s\ar - Engaging",
                                            addSpawn.CleanName())
                                        stopScriptNav()
                                        helpers.breakInvisForAdd()
                                        mq.cmdf("/target id %d", addSpawn.ID())
                                        mq.cmdf("/nav id %d log=error", addSpawn.ID())
                                        currentTarget = addSpawn
                                        engagedTarget = addSpawn
                                        navComplete = false
                                        break -- Exit the navigation loop to handle the add
                                    end

                                    -- Then check invisibility if no add was found and target is further than 100 units
                                    local targetDistance = currentNavTarget and currentNavTarget.Distance3D() or 0
                                    if targetDistance > 100 and helpers.groupNeedsInvis() then
                                        printf("\ayGroup needs invisibility during navigation - recasting...")
                                        -- Clear any existing navigation to prevent movement during cast
                                        stopScriptNav()

                                        -- Cast invisibility on group and self until successful or nav is stopped
                                        while navActive and helpers.groupNeedsInvis() and targetDistance > 100 do
                                            helpers.castGroupInvisibility()

                                            -- Update target distance in case we moved during the cast
                                            targetDistance = currentNavTarget and currentNavTarget.Distance3D() or 0

                                            -- Wait a bit before checking again
                                            for i = 1, 10 do -- 1 second delay between attempts
                                                if not navActive then break end
                                                coroutine.yield()
                                            end
                                        end

                                        -- Only resume navigation if we're still active and have a valid target
                                        if navActive and currentNavTarget and currentNavTarget() and not currentNavTarget.Dead() then
                                            mq.cmdf("/nav id %d log=error", currentNavTarget.ID())
                                            -- Small delay after resuming navigation
                                            for i = 1, 3 do
                                                if not navActive then break end
                                                coroutine.yield()
                                            end
                                        end
                                    end
                                    lastInvisCheck = os.clock()
                                end
                                coroutine.yield()
                            end
                        end
                    end
                end
            end

            ::combat::
            -- Quick check if target is dead
            if currentTarget and (not currentTarget() or currentTarget.Dead()) then
                currentTarget = nil
                engagedTarget = nil
                navComplete = true
                coroutine.yield() -- Allow one frame to process the target change
                goto continue     -- Go back to target selection
            end
            if currentTarget and currentTarget() and not currentTarget.Dead() then
                if (currentTarget.Distance3D() <= 60 or currentTarget.Distance() <= 50) then
                    --printf("\ayDEBUG: In range, checking group distance...")

                    -- Check if we're already in combat or have dangerous adds - if so, skip distance check
                    local inCombat = mq.TLO.Me.Combat()
                    local hasDangerousAdds = false

                    -- Check if any extended targets are dangerous adds (not PCs)
                    local xtargetCount = mq.TLO.Me.XTarget() or 0
                    if xtargetCount > 0 then
                        for i = 1, xtargetCount do
                            local xtarget = mq.TLO.Me.XTarget(i)
                            if xtarget() and xtarget.ID() > 0 then
                                local spawn = mq.TLO.Spawn(xtarget.ID())
                                if spawn() and not spawn.Dead() and spawn.Type() ~= "PC" then
                                    hasDangerousAdds = true
                                    break
                                end
                            end
                        end
                    end

                    local skipDistanceCheck = inCombat or hasDangerousAdds

                    --if skipDistanceCheck then
                    --printf("\ayDEBUG: %s - skipping group distance check",
                    --inCombat and "Already in combat" or "Adds detected")
                    --end

                    -- Check if all group members are within 120 range (unless we need to skip or it's disabled)
                    local allInRange = skipDistanceCheck or not checkGroupDistance
                    local memberStatus = {}

                    if not skipDistanceCheck and checkGroupDistance then
                        allInRange, memberStatus = helpers.getGroupMemberStatus(120)
                    end

                    if not allInRange then
                        printf("\ayWaiting for group members to get in range...")
                        for _, member in ipairs(memberStatus) do
                            if member.status == false then
                                printf("\ar%s is not in zone!", member.name)
                            elseif type(member.status) == "number" then
                                printf("\ay%s is %.1f units away (waiting...)", member.name, member.status)
                            end
                        end

                        -- Continuously navigate to target if it's more than 20 feet away while waiting for group
                        local mobDistance = currentTarget and currentTarget() and not currentTarget.Dead() and
                        currentTarget.Distance3D() or math.huge

                        if mobDistance > 20 then
                            -- Always navigate to keep up with mobile target
                            printf("\ayTarget is %.1f feet away, continuing navigation...", mobDistance)
                            mq.cmdf("/nav id %d log=error", currentTarget.ID())
                        else
                            -- Stop navigation if we're close enough (within 20 feet)
                            stopScriptNav()
                        end

                        -- Wait a bit before checking again
                        for i = 1, 10 do
                            if not navActive then break end
                            coroutine.yield()
                        end
                        -- Don't set navComplete yet, will check again next iteration
                    else
                        --printf("\ayDEBUG: All group members in range, setting up combat...")

                        if mq.TLO.Target.ID() ~= currentTarget.ID() then
                            mq.cmdf("/target id %d", currentTarget.ID())
                        end

                        if mq.TLO.Target.ID() == currentTarget.ID() then
                            if not mq.TLO.Me.Combat() then
                                --printf("\ayDEBUG: Enabling attack mode (in range)")
                                mq.cmd("/squelch /docommand /dgza /makemevisible")
                                mq.cmd("/attack on")
                                engagedTarget = currentTarget
                            end

                            if mq.TLO.Me.Combat() then
                                maintainCombatPosition()
                            end
                        end

                        for i = 1, 2 do
                            if not navActive then break end
                            coroutine.yield()
                        end
                        navComplete = true
                    end
                end
            else
                -- Add invisibility check when no valid targets
                if useInvis and helpers.groupNeedsInvis() then
                    printf("\ayNo valid targets - ensuring group invisibility...")
                    helpers.castGroupInvisibility()

                    -- Wait for cast to complete before sitting
                    for i = 1, 5 do -- 0.5 second delay for cast
                        if not navActive then break end
                        coroutine.yield()
                    end

                    if not mq.TLO.Me.Sitting() then
                        mq.cmd("/sit")
                    end
                end

                navComplete = true
                engagedTarget = nil

                -- Short wait before checking for targets again (more responsive)
                for i = 1, 1 do -- 0.1 second delay instead of 0.3
                    if not navActive then break end
                    coroutine.yield()
                end
            end
        end
    end)
end

-- icons for the checkboxes
local done = mq.FindTextureAnimation('A_TransparentCheckBoxPressed')
local notDone = mq.FindTextureAnimation('A_TransparentCheckBoxNormal')

-- Some WindowFlags
local WindowFlags = bit.bor(ImGuiWindowFlags.NoTitleBar, ImGuiWindowFlags.NoResize, ImGuiWindowFlags.AlwaysAutoResize)
local HoodWindowFlags = bit.bor(ImGuiWindowFlags.NoTitleBar, ImGuiWindowFlags.NoScrollbar, ImGuiWindowFlags.AlwaysAutoResize)

-- print format function
local function printf(...)
    print(string.format(...))
end

local oldZone = 0
local myZone = mq.TLO.Zone.ID
local showOnlyMissing = false
local minimize = false
local showGrind = false
local onlySpawned = false
local spawnUp = 0
local totalDone = ''
local currentTab = "Hunter"                          -- Track which tab is active
local hoodWindowSize = { width = 280, height = 355 } -- Saved size for Hood tab
local lastTab = "Hunter"                             -- Track the last active tab

-- shortening the mq bind for achievements
local myAch = mq.TLO.Achievement
local helpers = require("Hunterhood.helpers").new(myAch) -- Pass myAch to helpers

-- Current Achievement information for Hunter tab
local curHunterAch = {}
local myHunterSpawn = {}

-- nameMap that maps wrong achievement objective names to the ingame name.
local nameMap = {
    ["Pli Xin Liako"]             = "Pli Xin Laiko",
    ["Xetheg, Luclin's Warden"]   = "Xetheg, Luclin`s Warden",
    ["Itzal, Luclin's Hunter"]    = "Itzal, Luclin`s Hunter",
    ["Ol' Grinnin' Finley"]       = "Ol` Grinnin` Finley",
}

-- Track selected zone per group for Hood tab
local selected_zone_index = 1
local selected_index = 1 -- default to first expansion
-- Achievement information for Hood tab
local hoodAch = { ID = 0, Name = "", Count = 0, Spawns = {} }
local mobCheckboxes = {}
--local selectedZoneID = nil
local hasInitialized = false
--local lastHoodUpdate = 0
--local HOOD_UPDATE_INTERVAL = 1000 -- Update every second

-- User-added named NPCs for the Hood tab, keyed by zone ID as a string (newest first)
local customNpcInput = ""
local CUSTOM_NAMED_FILE = string.format('%s/HunterHood-CustomNamed.lua', mq.configDir)
local customNamedByZone = {}
do
    local ok, saved = pcall(dofile, CUSTOM_NAMED_FILE)
    if ok and type(saved) == 'table' then
        customNamedByZone = saved
    end
end

local function getCustomNamed(zoneID)
    if not zoneID then return {} end
    return customNamedByZone[tostring(zoneID)] or {}
end

-- Custom tooltips rebuild at most every 250ms. This keeps the displayed
-- distances effectively live without sorting and reading Distance3D() every
-- ImGui frame while the mouse is parked over a row.
local customTooltipCache = {}
local CUSTOM_TOOLTIP_CACHE_MS = 250
local CUSTOM_TOOLTIP_MAX_ROWS = 20

local function getCustomTooltipRows(zoneID, pattern)
    if type(pattern) ~= 'string' then return {}, 0 end
    local trimmed = pattern:match('^%s*(.-)%s*$')
    if trimmed == '' then return {}, 0 end

    local key = tostring(zoneID) .. '\1' .. trimmed:lower()
    local now = mq.gettime()
    local cached = customTooltipCache[key]
    if cached and (now - cached.time) < CUSTOM_TOOLTIP_CACHE_MS then
        return cached.rows, cached.total
    end

    local matches = helpers.findMatchingSpawns(trimmed, zoneID) or {}
    local rows = {}
    for _, match in ipairs(matches) do
        if match() and not match.Dead() then
            rows[#rows + 1] = {
                name = match.CleanName() or "unknown",
                distance = match.Distance3D(),
            }
        end
    end
    table.sort(rows, function(a, b)
        return (a.distance or math.huge) < (b.distance or math.huge)
    end)

    local total = #rows
    local shown = math.min(total, CUSTOM_TOOLTIP_MAX_ROWS)
    local top = {}
    for i = 1, shown do
        top[i] = rows[i]
    end

    -- Keep the cache from growing without bound.
    local count = 0
    for cacheKey, entry in pairs(customTooltipCache) do
        count = count + 1
        if (now - entry.time) > 4000 then
            customTooltipCache[cacheKey] = nil
        end
    end
    if count > 64 then
        customTooltipCache = {}
    end

    customTooltipCache[key] = { time = now, rows = top, total = total }
    return top, total
end

local function buildCustomSpawn(name, zoneID)
    local mappedName = nameMap[name] or name
    -- Custom entries are partial-name patterns, so use the nearest live match
    -- for the display ID. It is only used for stable ImGui IDs.
    local id = 0
    if not zoneID or zoneID == mq.TLO.Zone.ID() then
        local nearest = helpers.findNearestMatchingSpawn(mappedName, zoneID)
        id = nearest and nearest.ID() or 0
    end
    return {
        name = mappedName,
        done = false,
        id = id,
        isCustom = true,
    }
end

local function hoodListHasName(name)
    local target = (nameMap[name] or name):lower()
    for _, spawn in ipairs(hoodAch.Spawns) do
        if spawn.name:lower() == target then
            return true
        end
    end
    return false
end

local function addCustomNamed(zoneID, name)
    if not zoneID or type(name) ~= 'string' then return false end
    name = name:match('^%s*(.-)%s*$')
    if name == '' or hoodListHasName(name) then return false end

    local key = tostring(zoneID)
    local list = customNamedByZone[key]
    if not list then
        list = {}
        customNamedByZone[key] = list
    end

    table.insert(list, 1, name)
    table.insert(hoodAch.Spawns, 1, buildCustomSpawn(name, zoneID))
    mq.pickle(CUSTOM_NAMED_FILE, customNamedByZone)
    return true
end

local function removeCustomNamed(zoneID, name)
    if not zoneID or type(name) ~= 'string' then return false end

    local target = (nameMap[name] or name):lower()
    local key = tostring(zoneID)
    local list = customNamedByZone[key]
    if list then
        for i = #list, 1, -1 do
            local storedName = list[i]
            if type(storedName) == 'string' and (nameMap[storedName] or storedName):lower() == target then
                table.remove(list, i)
            end
        end
        if #list == 0 then
            customNamedByZone[key] = nil
        end
    end

    for i = #hoodAch.Spawns, 1, -1 do
        local spawn = hoodAch.Spawns[i]
        if spawn.isCustom and spawn.name:lower() == target then
            table.remove(hoodAch.Spawns, i)
        end
    end

    mobCheckboxes[name] = nil
    mq.pickle(CUSTOM_NAMED_FILE, customNamedByZone)
    return true
end

local function updateHunterTab()
    myHunterSpawn = {}
    curHunterAch = {}
    local achID = helpers.getCurrentZoneAchID(zoneMap)
    --printf('Debug: updateHunterTab called with achID: %s', tostring(achID))

    if achID and achID > 0 then
        local ach = myAch(achID)
        if not ach or not ach() then
            printf('Error: Achievement ID %d not found', achID)
            return
        end

        local achName = ach.Name() or "Unknown Achievement"
        local objCount = ach.ObjectiveCount() or 0
        --printf('Debug: Found achievement "%s" with %d objectives', achName, objCount)

        curHunterAch = {
            ID = achID,
            Name = achName,
            Count = objCount
        }
        printf('\a#f8bd21Updating Hunter Tab(\a#b08d42%s\a#f8bd21)', curHunterAch.Name)

        -- Get all objectives using robust repeat/until logic (like original HunterHUD)
        local i = 0
        repeat
            local objective = ach.ObjectiveByIndex(i)
            if objective and objective() then
                local objName = objective()
                if objName and objName ~= "" then
                    table.insert(myHunterSpawn, objName)
                end
            end
            i = i + 1
        until #myHunterSpawn >= curHunterAch.Count

        -- Debug output
        printf('\a#f8bd21Found %d mobs for %s', #myHunterSpawn, curHunterAch.Name)
        for i, mob in ipairs(myHunterSpawn) do
            printf('  %d. %s', i, mob)
        end

        printf('\a#f8bd21Hunter Tab Update Done(\a#b08d42%s\a#f8bd21)', curHunterAch.Name)
    else
        print('\a#f8bd21No Hunts found in \a#b08d42' .. (mq.TLO.Zone() or "current zone"))
    end
end

local function drawCheckBox(spawn)
    if myAch(curHunterAch.ID).Objective(spawn).Completed() then
        ImGui.DrawTextureAnimation(done, 15, 15)
        ImGui.SameLine()
    else
        ImGui.DrawTextureAnimation(notDone, 15, 15)
        ImGui.SameLine()
    end
end

local function textEnabled(spawn)
    -- Check if the spawn is up
    local spawnID = helpers.findSpawn(spawn, nameMap)
    local spawnObj = mq.TLO.Spawn(spawnID)
    local isUp = spawnID ~= 0 and spawnObj.ID() ~= nil

    -- Set text color based on spawn status
    if isUp then
        ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold for up
    else
        ImGui.PushStyleColor(ImGuiCol.Text, 0.5, 0.5, 0.5, 1)       -- Grey for down
    end

    ImGui.PushStyleColor(ImGuiCol.HeaderHovered, 0.33, 0.33, 0.33, 0.5)
    ImGui.PushStyleColor(ImGuiCol.HeaderActive, 0.0, 0.66, 0.33, 0.5)

    local selSpawn = ImGui.Selectable(spawn, false, ImGuiSelectableFlags.AllowDoubleClick)

    -- Handle right-click targeting
    if ImGui.IsItemClicked(1) then -- Right click (button 1)
        helpers.targetMobOrPH(spawn, mq.TLO.Zone.ID(), nameMap)
    end

    ImGui.PopStyleColor(3)

    -- Show PH info on hover
    if ImGui.IsItemHovered() then
        local zoneID = mq.TLO.Zone.ID()
        local phs = {}

        -- First try with the exact name
        local rawPhs = ph_list.getPlaceholders(spawn, zoneID)

        -- If no placeholders found, try with the mapped name
        if (not rawPhs or #rawPhs == 0) and nameMap[spawn] then
            rawPhs = ph_list.getPlaceholders(nameMap[spawn], zoneID) or {}
        end

        -- Process the placeholders we found
        for _, ph in ipairs(rawPhs or {}) do
            table.insert(phs, ph)
        end

        local spawnedPHs = {}
        local phCounts = {}
        local totalSpawned = 0

        for _, ph in ipairs(phs) do
            local phID = helpers.findSpawn(ph, nameMap)
            if phID > 0 then
                local phSpawn = mq.TLO.Spawn(phID)
                if phSpawn() and not phSpawn.Dead() then
                    local cleanName = phSpawn.CleanName() or ph
                    -- Use SpawnCount with exact matching to get the real count
                    local count = mq.TLO.SpawnCount('npc ="' .. cleanName .. '"')() or 0
                    if count > 0 then
                        phCounts[cleanName] = count
                        if not spawnedPHs[cleanName] then
                            table.insert(spawnedPHs, cleanName)
                        end
                    end
                end
            end
        end

        if #phs > 0 or #spawnedPHs > 0 then
            ImGui.BeginTooltip()
            ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1)
            ImGui.Text("PH(s) for " .. spawn .. ":")

            if #spawnedPHs > 0 then
                local totalSpawned = 0
                for _, phName in ipairs(spawnedPHs) do
                    totalSpawned = totalSpawned + (phCounts[phName] or 0)
                end

                ImGui.Text(string.format("\nCurrently spawned (x%d):", totalSpawned))
                for _, phName in ipairs(spawnedPHs) do
                    local count = phCounts[phName] or 1
                    ImGui.BulletText(string.format("%s (x%d)", phName, count))
                end
            end

            if #phs > 0 then
                ImGui.Text("\nPossible Placeholders:")
                for _, ph in ipairs(phs) do
                    ImGui.Text("- " .. ph)
                end
            end

            ImGui.PopStyleColor()
            ImGui.EndTooltip()
        end
    end

    if selSpawn and ImGui.IsMouseDoubleClicked(0) then
        if isUp then
            -- Named is up, navigate to it
            mq.cmdf('/nav id %d log=error', spawnID)
            printf('\ayMoving to \ag%s', spawn)
        else
            -- Named is not up, find and navigate to nearest PH
            local zoneID = mq.TLO.Zone.ID()

            -- Try with the exact name first
            local phs = ph_list.getPlaceholders(spawn, zoneID)

            -- If no placeholders found, try with the mapped name
            if (not phs or #phs == 0) and nameMap[spawn] then
                phs = ph_list.getPlaceholders(nameMap[spawn], zoneID) or {}
            end

            if #phs > 0 then
                -- Find the nearest PH
                local nearestPh = nil
                local minDist = math.huge

                for _, ph in ipairs(phs) do
                    local phID = helpers.findSpawn(ph, nameMap)
                    local phSpawn = mq.TLO.Spawn(phID)

                    if phSpawn and phSpawn.ID() and phSpawn.ID() > 0 then
                        local dist = phSpawn.Distance3D() or math.huge
                        if dist < minDist then
                            minDist = dist
                            nearestPh = phSpawn
                        end
                    end
                end

                if nearestPh then
                    mq.cmdf('/nav id %d log=error', nearestPh.ID())
                    printf('\ayNamed \ag%s\ay not up, moving to nearest PH: \ag%s', spawn,
                        nearestPh.CleanName() or "unknown")
                else
                    printf('\arNo placeholders found for \ag%s\ar in zone', spawn)
                end
            else
                printf('\arNo placeholders found for \ag%s\ar in zone', spawn)
            end
        end
    end
end

local function hunterProgress()
    local pct, doneText = helpers.getPctCompleted(curHunterAch.ID, myHunterSpawn, curHunterAch)
    totalDone = doneText -- Keep the global variable updated
    local x, y = ImGui.GetContentRegionAvail()
    ImGui.PushStyleColor(ImGuiCol.PlotHistogram, 0.690, 0.553, 0.259, 0.5)
    ImGui.PushStyleColor(ImGuiCol.FrameBg, 0.33, 0.33, 0.33, 0.5)
    ImGui.PushStyleColor(ImGuiCol.Text, 1.0, 1.0, 1.0, 1.0) -- Text color (white)
    ImGui.SetWindowFontScale(0.85)
    ImGui.Indent(2)
    ImGui.ProgressBar(pct, x - 4, 16, totalDone)
    ImGui.PopStyleColor(3)
    ImGui.SetWindowFontScale(1)
end

local function createLines(spawn)
    -- Check if we should skip non-spawned mobs when onlySpawned is true
    if onlySpawned then
        local spawnID = helpers.findSpawn(spawn, nameMap)
        local isUp = spawnID ~= 0 and mq.TLO.Spawn(spawnID).ID() ~= nil
        if not isUp then
            return -- Skip this spawn if it's not up and we're only showing spawned
        end
    end

    -- Draw the checkbox
    drawCheckBox(spawn)

    --[[ -- Commented out PH count display for Hunter tab
    -- Get PH count and display it
    local zoneID = mq.TLO.Zone.ID()
    local phs = {}

    -- First try with the exact name
    local rawPhs = ph_list.getPlaceholders(spawn, zoneID)

    -- If no placeholders found, try with the mapped name
    if (not rawPhs or #rawPhs == 0) and nameMap[spawn] then
        rawPhs = ph_list.getPlaceholders(nameMap[spawn], zoneID) or {}
    end

    -- Process the placeholders we found
    for _, ph in ipairs(rawPhs or {}) do
        table.insert(phs, ph)
    end

    local totalSpawned = 0
    local phCounts = {}

    for _, ph in ipairs(phs) do
        local phID = helpers.findSpawn(ph, nameMap)
        if phID > 0 then
            local phSpawn = mq.TLO.Spawn(phID)
            if phSpawn() and not phSpawn.Dead() then
                local cleanName = phSpawn.CleanName() or ph
                -- Use SpawnCount with exact matching to get the real count
                local count = mq.TLO.SpawnCount('npc ="' .. cleanName .. '"')() or 0
                if count > 0 then
                    phCounts[cleanName] = count
                    totalSpawned = totalSpawned + count
                end
            end
        end
    end

    -- Display PH count if any are spawned
    if totalSpawned > 0 then
        ImGui.SameLine()
        ImGui.PushStyleColor(ImGuiCol.Text, 0.0, 0.95, 0.0, 1) -- Lime green color
        ImGui.Text(string.format("%d", totalSpawned))
        ImGui.PopStyleColor()
        ImGui.SameLine()
    end
    --]] -- End commented section

    -- Draw the mob name
    textEnabled(spawn)
end

-- Simplified popup menu for HunterHood tab
local function hoodPopupmenu()
    ImGui.SetCursorPosX((ImGui.GetWindowWidth() - ImGui.CalcTextSize('HunterHood')) * 0.5)
    ImGui.TextColored(0.973, 0.741, 0.129, 1, 'HunterHood')
    ImGui.Separator()
    ImGui.PushStyleColor(ImGuiCol.Text, 0.690, 0.553, 0.259, 1)
    ImGui.PushStyleColor(ImGuiCol.HeaderHovered, 0.33, 0.33, 0.33, 0.5)
    ImGui.PushStyleColor(ImGuiCol.HeaderActive, 0.0, 0.66, 0.33, 0.5)

    if ImGui.Selectable('Stop HunterHood') then
        Open = false
    end

    ImGui.PopStyleColor(3)
    ImGui.EndPopup()
end

local function popupmenu()
    ImGui.SetCursorPosX((ImGui.GetWindowWidth() - ImGui.CalcTextSize('HunterHUD')) * 0.5)
    ImGui.TextColored(0.973, 0.741, 0.129, 1, 'HunterHUD')
    ImGui.Separator()
    ImGui.PushStyleColor(ImGuiCol.Text, 0.690, 0.553, 0.259, 1)
    ImGui.PushStyleColor(ImGuiCol.HeaderHovered, 0.33, 0.33, 0.33, 0.5)
    ImGui.PushStyleColor(ImGuiCol.HeaderActive, 0.0, 0.66, 0.33, 0.5)

    minimize = ImGui.MenuItem('Minimize', '', minimize)
    if ImGui.Selectable('Hide') then
        printf('\a#f8bd21Hiding HunterHud(\a#b08d42\'/hh\' to show\ax)')
        ShowUI = not ShowUI
    end
    onlySpawned = ImGui.MenuItem('Toggle Spawned Only', '', onlySpawned)
    showOnlyMissing = ImGui.MenuItem('Toggle Missing Hunts', '', showOnlyMissing)
    ImGui.Separator()
    ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1)
    if ImGui.Selectable('Stop HunterHUD') then Open = false end
    ImGui.PopStyleColor(4)
    ImGui.EndPopup()
end

local function PCList()
    ImGui.SetCursorPosX((ImGui.GetWindowWidth() - ImGui.CalcTextSize('Players in Zone')) * 0.5)
    ImGui.TextColored(0.973, 0.741, 0.129, 1, 'Players in Zone')
    ImGui.Separator()
    ImGui.PushStyleColor(ImGuiCol.Text, 0.690, 0.553, 0.259, 1)
    --ImGui.PushStyleColor(ImGuiCol.HeaderHovered, 0.33, 0.33, 0.33, 0.5)
    --ImGui.PushStyleColor(ImGuiCol.HeaderActive, 0.0, 0.66, 0.33, 0.5)

    for i = 1, mq.TLO.SpawnCount('pc')() do
        local player = mq.TLO.NearestSpawn(i, 'pc')
        ImGui.Text(string.format('%s [%d - %s] - %s', player.Name(), player.Level(), player.Class(),
            player.Guild() or 'No Guild'))
    end
    ImGui.Separator()
    ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1)
    --bottom line
    ImGui.PopStyleColor(2)
    ImGui.EndPopup()
end

local function InfoLine()
    ImGui.Separator()

    -- Make the icon clickable with black background and no border
    ImGui.PushStyleColor(ImGuiCol.Button, 0, 0, 0, 1)           -- Black background
    ImGui.PushStyleColor(ImGuiCol.ButtonHovered, 0, 0, 0, 1)      -- Black background on hover
    ImGui.PushStyleColor(ImGuiCol.ButtonActive, 0, 0, 0, 1)       -- Black background when pressed
    ImGui.PushStyleColor(ImGuiCol.Text, 0.690, 0.553, 0.259, 1) -- Original icon color
    ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 0)           -- No border

    if ImGui.Button('\xee\x9f\xbc##pc_count_info') then
        mq.cmd("/who pc")
    end

    -- Handle right-click for / command
    if ImGui.IsItemClicked(1) then -- Right click (button 1)
        mq.cmd("/")
    end

    ImGui.PopStyleVar(1)  -- Pop the border style
    ImGui.PopStyleColor(4) -- Pop the colors

    if ImGui.IsItemHovered() then
        ImGui.BeginTooltip()
        ImGui.Text("Left click for /who PC")
        ImGui.Text("Right click for /")
        ImGui.EndTooltip()
    end

    ImGui.SameLine()
    local pcs = mq.TLO.SpawnCount('pc')() - mq.TLO.SpawnCount('group pc')()
    local nonGuildCount = helpers.checkNonGuildInRange(panicRange)

    if pcs > 50 then
        ImGui.TextColored(0.95, 0.05, 0.05, 1, tostring(pcs) .. " (" .. tostring(nonGuildCount) .. ")")
    elseif pcs > 25 then
        ImGui.TextColored(0.95, 0.95, 0.05, 1, tostring(pcs) .. " (" .. tostring(nonGuildCount) .. ")")
    elseif pcs > 0 then
        ImGui.TextColored(0.05, 0.95, 0.05, 1, tostring(pcs) .. " (" .. tostring(nonGuildCount) .. ")")
    else
        ImGui.TextDisabled(tostring(pcs) .. " (" .. tostring(nonGuildCount) .. ")")
    end

    ImGui.SameLine()
    ImGui.TextDisabled('|')
    if mq.TLO.Group() ~= nil then
        for i = 0, mq.TLO.Group.Members() do
            local member = mq.TLO.Group.Member(i)
            if member.Present() and not member.Mercenary() then
                ImGui.SameLine()
                if not member.Invis() then
                    ImGui.TextColored(0.0, 0.95, 0.0, 1, 'F' .. i + 1)
                elseif member.Invis('NORMAL')() and not member.Invis('IVU')() then
                    ImGui.TextDisabled('F' .. i + 1)
                end
            end
        end
    else
        if not mq.TLO.Me.Invis() then
            ImGui.SameLine()
            ImGui.TextColored(0.0, 0.95, 0.0, 1, 'F1')
        end
    end
    ImGui.SameLine()
    ImGui.TextDisabled('|')
    ImGui.SameLine()
    spawnUp = 0
    if spawnUp == 0 then ImGui.TextDisabled('\xee\x9f\xb5') end
    if spawnUp == 1 then ImGui.TextColored(0.973, 0.741, 0.129, 1, '\xee\x9f\xb5') end
    if spawnUp == 2 then ImGui.TextColored(0.0129, 0.973, 0.129, 1, '\xee\x9f\xb5') end
end


local function RenderTitle()
    ImGui.SetWindowFontScale(1.15)
    local title = 0
    if curHunterAch.ID then
        title = curHunterAch.Name
    else
        title = mq.TLO.Zone.Name()
    end
    ImGui.SetCursorPosX((ImGui.GetWindowWidth() - ImGui.CalcTextSize(title)) * 0.5)
    ImGui.TextColored(0.973, 0.741, 0.129, 1, title)
    ImGui.SetWindowFontScale(1)
    if ImGui.BeginPopupContextItem('titlepopup') then
        popupmenu()
    end
end

local function RenderOptionsWindow()
    if showOptionsWindow then
        ImGui.SetNextWindowSize(175, 305, ImGuiCond.FirstUseEver)

        -- Only remove title bar, keep resize functionality
        local windowFlags = ImGuiWindowFlags.NoTitleBar

        -- Use a dummy variable for the open state to avoid conflicts
        local dummyOpen = true
        if ImGui.Begin('HunterHood Settings', dummyOpen, windowFlags) then
            -- Apply gold color scheme
            ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold text
            --ImGui.Text("HunterHood Options")
            ImGui.PopStyleColor(1)

            ImGui.PushStyleColor(ImGuiCol.Separator, 0.973, 0.741, 0.129, 1) -- Gold separator
            ImGui.Separator()
            ImGui.PopStyleColor(1)

            -- Navigation Settings
            ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold text
            ImGui.Text("Navigation Settings:")
            ImGui.PopStyleColor(1)

            -- Style the checkbox to match theme
            ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 1) -- Add visible border
            ImGui.PushStyleColor(ImGuiCol.FrameBg, 0, 0, 0, 1) -- Black background
            ImGui.PushStyleColor(ImGuiCol.FrameBgHovered, 0.1, 0.1, 0.1, 1) -- Dark gray hover
            ImGui.PushStyleColor(ImGuiCol.FrameBgActive, 0.2, 0.2, 0.2, 1) -- Darker gray active
            ImGui.PushStyleColor(ImGuiCol.CheckMark, 0.2, 0.6, 1.0, 1) -- Bright blue matching Hood tab
            ImGui.PushStyleColor(ImGuiCol.Border, 0.973, 0.741, 0.129, 1) -- Gold border

            -- Set text color based on checkbox state
            if useInvis then
                ImGui.PushStyleColor(ImGuiCol.Text, 0, 1, 0, 1) -- Green when checked
            else
                ImGui.PushStyleColor(ImGuiCol.Text, 0.5, 0.5, 0.5, 1) -- Greyed out when unchecked
            end

            local newUseInvis = ImGui.Checkbox("Use Invis", useInvis)
            if newUseInvis ~= useInvis then
                useInvis = newUseInvis
                helpers.setUseInvis(useInvis)
            end

            ImGui.PopStyleColor(6) -- Pop all checkbox colors
            ImGui.PopStyleVar(1) -- Pop the border style

            if ImGui.IsItemHovered() then
                ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold tooltip text
                ImGui.SetTooltip("Use Invis while navigating between mobs")
                ImGui.PopStyleColor(1)
            end

            -- Show priority invis character next to checkbox
            if useInvis then
                local invisMethod = helpers.getBestInvisMethod()
                if invisMethod then
                    ImGui.SameLine()
                    ImGui.PushStyleColor(ImGuiCol.Text, 0.2, 0.8, 1.0, 1) -- Light blue for method info
                    local memberName = invisMethod.member.name
                    ImGui.Text("(" .. memberName .. ")")
                    ImGui.PopStyleColor(1)
                else
                    ImGui.SameLine()
                    ImGui.PushStyleColor(ImGuiCol.Text, 1.0, 0.5, 0.5, 1) -- Red for no method
                    ImGui.Text("(N/A)")
                    ImGui.PopStyleColor(1)
                end
            end

            -- Add spacing before next checkbox
            ImGui.Spacing()

            -- Style the checkbox for prioritize named mobs
            ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 1) -- Add visible border
            ImGui.PushStyleColor(ImGuiCol.FrameBg, 0, 0, 0, 1) -- Black background
            ImGui.PushStyleColor(ImGuiCol.FrameBgHovered, 0.1, 0.1, 0.1, 1) -- Dark gray hover
            ImGui.PushStyleColor(ImGuiCol.FrameBgActive, 0.2, 0.2, 0.2, 1) -- Darker gray active
            ImGui.PushStyleColor(ImGuiCol.CheckMark, 0.2, 0.6, 1.0, 1) -- Bright blue matching Hood tab
            ImGui.PushStyleColor(ImGuiCol.Border, 0.973, 0.741, 0.129, 1) -- Gold border

            -- Set text color based on checkbox state
            if prioritizeNamedMobs then
                ImGui.PushStyleColor(ImGuiCol.Text, 0, 1, 0, 1) -- Green when checked
            else
                ImGui.PushStyleColor(ImGuiCol.Text, 0.5, 0.5, 0.5, 1) -- Greyed out when unchecked
            end

            local newPrioritizeNamed = ImGui.Checkbox("Prioritize Named", prioritizeNamedMobs)
            if newPrioritizeNamed ~= prioritizeNamedMobs then
                prioritizeNamedMobs = newPrioritizeNamed
            end

            ImGui.PopStyleColor(6) -- Pop all checkbox colors
            ImGui.PopStyleVar(1) -- Pop the border style

            if ImGui.IsItemHovered() then
                ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold tooltip text
                ImGui.SetTooltip("Always target named mobs over placeholders, even if placeholders are closer")
                ImGui.PopStyleColor(1)
            end

            -- Add spacing before next checkbox
            ImGui.Spacing()

            -- Style the checkbox for group distance check
            ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 1) -- Add visible border
            ImGui.PushStyleColor(ImGuiCol.FrameBg, 0, 0, 0, 1) -- Black background
            ImGui.PushStyleColor(ImGuiCol.FrameBgHovered, 0.1, 0.1, 0.1, 1) -- Dark gray hover
            ImGui.PushStyleColor(ImGuiCol.FrameBgActive, 0.2, 0.2, 0.2, 1) -- Darker gray active
            ImGui.PushStyleColor(ImGuiCol.CheckMark, 0.2, 0.6, 1.0, 1) -- Bright blue matching Hood tab
            ImGui.PushStyleColor(ImGuiCol.Border, 0.973, 0.741, 0.129, 1) -- Gold border

            -- Set text color based on checkbox state
            if checkGroupDistance then
                ImGui.PushStyleColor(ImGuiCol.Text, 0, 1, 0, 1) -- Green when checked
            else
                ImGui.PushStyleColor(ImGuiCol.Text, 0.5, 0.5, 0.5, 1) -- Greyed out when unchecked
            end

            local newCheckGroupDistance = ImGui.Checkbox("Group Watch", checkGroupDistance)
            if newCheckGroupDistance ~= checkGroupDistance then
                checkGroupDistance = newCheckGroupDistance
            end

            ImGui.PopStyleColor(6) -- Pop all checkbox colors
            ImGui.PopStyleVar(1) -- Pop the border style

            if ImGui.IsItemHovered() then
                ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold tooltip text
                ImGui.SetTooltip("Wait for all group members to be within 120 feet before engaging mobs")
                ImGui.PopStyleColor(1)
            end

            -- Auto Resume checkbox
            ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 1) -- Add visible border
            ImGui.PushStyleColor(ImGuiCol.FrameBg, 0, 0, 0, 1) -- Black background
            ImGui.PushStyleColor(ImGuiCol.FrameBgHovered, 0.1, 0.1, 0.1, 1) -- Dark gray hover
            ImGui.PushStyleColor(ImGuiCol.FrameBgActive, 0.2, 0.2, 0.2, 1) -- Darker gray active
            ImGui.PushStyleColor(ImGuiCol.CheckMark, 0.2, 0.6, 1.0, 1) -- Bright blue matching Hood tab
            ImGui.PushStyleColor(ImGuiCol.Border, 0.973, 0.741, 0.129, 1) -- Gold border

            -- Set text color based on checkbox state
            if autoResumeEnabled then
                ImGui.PushStyleColor(ImGuiCol.Text, 0, 1, 0, 1) -- Green when checked
            else
                ImGui.PushStyleColor(ImGuiCol.Text, 0.5, 0.5, 0.5, 1) -- Greyed out when unchecked
            end

            local newAutoResumeEnabled = ImGui.Checkbox("Auto Resume", autoResumeEnabled)
            if newAutoResumeEnabled ~= autoResumeEnabled then
                autoResumeEnabled = newAutoResumeEnabled
            end

            ImGui.PopStyleColor(6) -- Pop all checkbox colors
            ImGui.PopStyleVar(1) -- Pop the border style

            if ImGui.IsItemHovered() then
                ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold tooltip text
                ImGui.SetTooltip("Automatically resume navigation 5 seconds after breaking it before combat. Once engaged, it never interrupts stick/facing.")
                ImGui.PopStyleColor(1)
            end

            -- Auto Remove checkbox
            ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 1) -- Add visible border
            ImGui.PushStyleColor(ImGuiCol.FrameBg, 0, 0, 0, 1) -- Black background
            ImGui.PushStyleColor(ImGuiCol.FrameBgHovered, 0.1, 0.1, 0.1, 1) -- Dark gray hover
            ImGui.PushStyleColor(ImGuiCol.FrameBgActive, 0.2, 0.2, 0.2, 1) -- Darker gray active
            ImGui.PushStyleColor(ImGuiCol.CheckMark, 0.2, 0.6, 1.0, 1) -- Bright blue matching Hood tab
            ImGui.PushStyleColor(ImGuiCol.Border, 0.973, 0.741, 0.129, 1) -- Gold border

            -- Set text color based on checkbox state
            if autoRemoveEnabled then
                ImGui.PushStyleColor(ImGuiCol.Text, 0, 1, 0, 1) -- Green when checked
            else
                ImGui.PushStyleColor(ImGuiCol.Text, 0.5, 0.5, 0.5, 1) -- Greyed out when unchecked
            end

            local newAutoRemoveEnabled = ImGui.Checkbox("Auto Remove", autoRemoveEnabled)
            if newAutoRemoveEnabled ~= autoRemoveEnabled then
                autoRemoveEnabled = newAutoRemoveEnabled
                autoRemoveNextCheck = 0 -- Check immediately when enabled
            end

            ImGui.PopStyleColor(6) -- Pop all checkbox colors
            ImGui.PopStyleVar(1) -- Pop the border style

            if ImGui.IsItemHovered() then
                ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold tooltip text
                ImGui.SetTooltip("Automatically uncheck named mobs once their achievement objective is complete")
                ImGui.PopStyleColor(1)
            end

            ImGui.PushStyleColor(ImGuiCol.Separator, 0.973, 0.741, 0.129, 1) -- Gold separator
            ImGui.Separator()
            ImGui.PopStyleColor(1)

            -- Z-Axis Settings for PH Handling
            ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold text
            ImGui.Text("Distance Settings:")
            ImGui.PopStyleColor(1)

            -- Max Range for Pulling
            ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 1) -- Add visible border
            ImGui.PushStyleColor(ImGuiCol.FrameBg, 0, 0, 0, 1) -- Black background
            ImGui.PushStyleColor(ImGuiCol.FrameBgHovered, 0.1, 0.1, 0.1, 1) -- Dark gray hover
            ImGui.PushStyleColor(ImGuiCol.FrameBgActive, 0.2, 0.2, 0.2, 1) -- Darker gray active
            ImGui.PushStyleColor(ImGuiCol.Text, 0, 1, 0, 1) -- Green text (same as Use Invis when checked)
            ImGui.PushStyleColor(ImGuiCol.Border, 0.973, 0.741, 0.129, 1) -- Gold border

            ImGui.SetNextItemWidth(100) -- Width for input field with built-in +/- buttons
            local oldPullRadius = pullRadius
            pullRadius = ImGui.InputInt("##maxrange", pullRadius)
            -- Update pull radius if changed
            if pullRadius ~= oldPullRadius then
                pullRadius = math.max(1, math.min(pullRadius, 9999))
                --printf("\ayRange changed to %d, updating circle", pullRadius)
                -- Update custom circle
                helpers.showReferenceCircle(referenceX, referenceY, referenceZ, pullRadius)
            end

            ImGui.SameLine()
            ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold text
            ImGui.Text("Range")
            ImGui.PopStyleColor(1)

            ImGui.PopStyleColor(5) -- Pop Max Range input field colors
            ImGui.PopStyleVar(1) -- Pop the border style

            -- Z-High input field
            ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 1) -- Add visible border
            ImGui.PushStyleColor(ImGuiCol.FrameBg, 0, 0, 0, 1) -- Black background
            ImGui.PushStyleColor(ImGuiCol.FrameBgHovered, 0.1, 0.1, 0.1, 1) -- Dark gray hover
            ImGui.PushStyleColor(ImGuiCol.FrameBgActive, 0.2, 0.2, 0.2, 1) -- Darker gray active
            ImGui.PushStyleColor(ImGuiCol.Text, 0, 1, 0, 1) -- Green text (same as Use Invis when checked)
            ImGui.PushStyleColor(ImGuiCol.Border, 0.973, 0.741, 0.129, 1) -- Gold border

            ImGui.SetNextItemWidth(100) -- Width for input field with built-in +/- buttons
            local oldZHigh = zHighValue
            zHighValue = ImGui.InputInt("##zhigh", zHighValue)
            if zHighValue ~= oldZHigh then
                -- Ensure zHighValue never goes lower than 1 and always stays positive
                if zHighValue < 1 then
                    zHighValue = 1
                end
            end

            ImGui.SameLine()
            ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold text
            ImGui.Text("Z-High")
            ImGui.PopStyleColor(1)

            ImGui.PopStyleColor(5) -- Pop Z-High input field colors
            ImGui.PopStyleVar(1) -- Pop the border style

            -- Z-Low input field with same styling
            ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 1) -- Add visible border
            ImGui.PushStyleColor(ImGuiCol.FrameBg, 0, 0, 0, 1) -- Black background
            ImGui.PushStyleColor(ImGuiCol.FrameBgHovered, 0.1, 0.1, 0.1, 1) -- Dark gray hover
            ImGui.PushStyleColor(ImGuiCol.FrameBgActive, 0.2, 0.2, 0.2, 1) -- Darker gray active
            ImGui.PushStyleColor(ImGuiCol.Text, 0, 1, 0, 1) -- Green text (same as Use Invis when checked)
            ImGui.PushStyleColor(ImGuiCol.Border, 0.973, 0.741, 0.129, 1) -- Gold border

            ImGui.SetNextItemWidth(100) -- Width for input field with built-in +/- buttons
            local oldZLow = zLowValue
            zLowValue = ImGui.InputInt("##zlow", zLowValue)
            if zLowValue ~= oldZLow then
                -- Ensure zLowValue never goes higher than -1 and always stays negative
                if zLowValue > -1 then
                    zLowValue = -1
                end
            end

            ImGui.SameLine()
            ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold text
            ImGui.Text("Z-Low")
            ImGui.PopStyleColor(1)

            ImGui.PopStyleColor(5) -- Pop Z-Low input field colors
            ImGui.PopStyleVar(1) -- Pop the border style

            ImGui.PushStyleColor(ImGuiCol.Separator, 0.973, 0.741, 0.129, 1) -- Gold separator
            ImGui.Separator()
            ImGui.PopStyleColor(1)

            -- Panic Detection Settings
            ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold text
            ImGui.Text("Everybody Panic!:")
            ImGui.PopStyleColor(1)

            -- Style for checkbox to match theme
            ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 1) -- Add visible border
            ImGui.PushStyleColor(ImGuiCol.FrameBg, 0, 0, 0, 1) -- Black background
            ImGui.PushStyleColor(ImGuiCol.FrameBgHovered, 0.1, 0.1, 0.1, 1) -- Dark gray hover
            ImGui.PushStyleColor(ImGuiCol.FrameBgActive, 0.2, 0.2, 0.2, 1) -- Darker gray active
            ImGui.PushStyleColor(ImGuiCol.CheckMark, 0.2, 0.6, 1.0, 1) -- Bright blue matching Hood tab
            ImGui.PushStyleColor(ImGuiCol.Border, 0.973, 0.741, 0.129, 1) -- Gold border

            -- Set text color based on checkbox state
            if panicEnabled then
                ImGui.PushStyleColor(ImGuiCol.Text, 0, 1, 0, 1) -- Green when enabled (panic)
            else
                ImGui.PushStyleColor(ImGuiCol.Text, 0.5, 0.5, 0.5, 1) -- Greyed out when disabled
            end

            local newPanicEnabled = ImGui.Checkbox("Panic", panicEnabled)
            if newPanicEnabled ~= panicEnabled then
                panicEnabled = newPanicEnabled
            end

            ImGui.PopStyleColor(6) -- Pop all checkbox colors
            ImGui.PopStyleVar(1) -- Pop the border style

            if ImGui.IsItemHovered() then
                ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold tooltip text
                ImGui.SetTooltip("Stop navigation & cast invis when non-guild players enter range")
                ImGui.PopStyleColor(1)
            end

            -- Add Sound checkbox next to Panic
            ImGui.SameLine()
            ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 1) -- Add visible border
            ImGui.PushStyleColor(ImGuiCol.FrameBg, 0, 0, 0, 1) -- Black background
            ImGui.PushStyleColor(ImGuiCol.FrameBgHovered, 0.1, 0.1, 0.1, 1) -- Dark gray hover
            ImGui.PushStyleColor(ImGuiCol.FrameBgActive, 0.2, 0.2, 0.2, 1) -- Darker gray active
            ImGui.PushStyleColor(ImGuiCol.CheckMark, 0.2, 0.6, 1.0, 1) -- Bright blue matching Hood tab
            ImGui.PushStyleColor(ImGuiCol.Border, 0.973, 0.741, 0.129, 1) -- Gold border

            -- Set text color based on checkbox state
            if panicSoundEnabled then
                ImGui.PushStyleColor(ImGuiCol.Text, 0, 1, 0, 1) -- Green when enabled (sound active)
            else
                ImGui.PushStyleColor(ImGuiCol.Text, 0.5, 0.5, 0.5, 1) -- Greyed out when disabled
            end

            local newPanicSoundEnabled = ImGui.Checkbox("Sound", panicSoundEnabled)
            if newPanicSoundEnabled ~= panicSoundEnabled then
                panicSoundEnabled = newPanicSoundEnabled
            end

            ImGui.PopStyleColor(6) -- Pop all checkbox colors
            ImGui.PopStyleVar(1) -- Pop the border style

            if ImGui.IsItemHovered() then
                ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold tooltip text
                ImGui.SetTooltip("Play sound when non-guild players enter range")
                ImGui.PopStyleColor(1)
            end

            -- Add spacing before range input
            ImGui.Spacing()

            -- Range input with stepper (matching Z-High/Low style)
            ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 1) -- Add visible border
            ImGui.PushStyleColor(ImGuiCol.FrameBg, 0, 0, 0, 1) -- Black background
            ImGui.PushStyleColor(ImGuiCol.FrameBgHovered, 0.1, 0.1, 0.1, 1) -- Dark gray hover
            ImGui.PushStyleColor(ImGuiCol.FrameBgActive, 0.2, 0.2, 0.2, 1) -- Darker gray active
            ImGui.PushStyleColor(ImGuiCol.Text, 0, 1, 0, 1) -- Green text (same as Use Invis when checked)
            ImGui.PushStyleColor(ImGuiCol.Border, 0.973, 0.741, 0.129, 1) -- Gold border

            ImGui.SetNextItemWidth(100) -- Width for input field with built-in +/- buttons
            local oldPanicRange = panicRange
            panicRange = ImGui.InputInt("##panicrange", panicRange)
            if panicRange ~= oldPanicRange then
                -- Ensure panicRange stays within bounds (50-500)
                panicRange = math.max(50, math.min(9999, panicRange))
            end

            ImGui.SameLine()
            ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold text
            ImGui.Text("Range")
            ImGui.PopStyleColor(1)

            ImGui.PopStyleColor(5) -- Pop range input field colors
            ImGui.PopStyleVar(1) -- Pop the border style

            if ImGui.IsItemHovered() then
                ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold tooltip text
                ImGui.SetTooltip("Detection range for non-guild players (50-9999)")
                ImGui.PopStyleColor(1)
            end

            -- Always show non-guild count for awareness (untethered from panic checkbox)
            ImGui.Spacing()
            local nonGuildCount = helpers.checkNonGuildInRange(panicRange)

            -- Show count with different color based on panic state
            if panicEnabled then
                ImGui.PushStyleColor(ImGuiCol.Text, 1, 1, 0, 1) -- Red text for warning when panic enabled
            else
                ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Gold text for awareness when panic disabled
            end
            ImGui.Text(string.format("Non-Guild in Range: %d", nonGuildCount))
            ImGui.PopStyleColor(1)

            ImGui.PushStyleColor(ImGuiCol.Separator, 0.973, 0.741, 0.129, 1) -- Gold separator
            ImGui.Separator()
            ImGui.PopStyleColor(1)
        end

        ImGui.End()
    end
end

local function RenderHunter()
    --printf('Debug: RenderHunter called, myHunterSpawn count: %d', #myHunterSpawn) --debug
    hunterProgress()
    if not minimize then
        ImGui.Separator()
        --printf('Debug: Showing %d mobs', #myHunterSpawn) --debug
        -- Always show all mobs, but use different styling based on completion and spawn status
        for _, hunterSpawn in ipairs(myHunterSpawn) do
            if showOnlyMissing then
                if not myAch(curHunterAch.ID).Objective(hunterSpawn).Completed() then
                    createLines(hunterSpawn)
                end
            else
                createLines(hunterSpawn)
            end
        end
    end
end

local function updateHoodAchievement(zoneID)
    hoodAch = { ID = 0, Name = "", Count = 0, Spawns = {}, zoneID = zoneID }
    mobCheckboxes = mobCheckboxes or {}

    if not zoneID then return false end

    local achID = helpers.getHoodAchID(zoneID, zoneMap) or 0

    if achID == 0 then
        local zoneName = mq.TLO.Zone(zoneID) and mq.TLO.Zone(zoneID).Name() or ("Zone %d"):format(zoneID)

        local patterns = {
            "Hunter of the " .. zoneName,
            "Hunter of " .. zoneName,
            zoneName .. " Hunter"
        }

        for _, pattern in ipairs(patterns) do
            local ach = myAch(pattern)
            if ach and ach() and ach.ID() > 0 then
                achID = ach.ID()
                break
            end
        end

        if achID == 0 then
            return false
        end
    end

    local ach = myAch(achID)
    if not ach or not ach() or ach.ID() == 0 then
        printf("Invalid achievement ID: %d for zone ID: %d", achID, zoneID)
        return false
    end

    local achName = ach.Name() or "Hunter Achievement"
    local achCount = ach.ObjectiveCount() or 0

    hoodAch.ID = achID
    hoodAch.Name = achName
    hoodAch.Count = achCount
    hoodAch.Spawns = {}
    hoodAch.zoneID = zoneID

    -- Get all objectives using robust repeat/until logic (like original HunterHUD)
    local i = 0
    repeat
        local objective = ach.ObjectiveByIndex(i)
        if not objective or not objective() then
            objective = ach.Objective(i)
        end

        if objective and objective() ~= nil then
            local objName = objective()
            if type(objName) == "string" and objName ~= "" then
                local originalName = objName                   -- Store the original achievement name
                local mappedName = nameMap[objName] or objName -- Get the mapped name if it exists

                table.insert(hoodAch.Spawns, {
                    name = mappedName,           -- Use mapped name for spawn finding
                    originalName = originalName, -- Keep original for achievement checking
                    done = objective.Completed() or false,
                    id = helpers.findSpawn(mappedName, nameMap) or 0
                })
            end
        end
        i = i + 1
    until #hoodAch.Spawns >= achCount

    -- Prepend user-added named NPCs so they always appear at the top (newest first)
    local customNames = getCustomNamed(zoneID)
    for i = #customNames, 1, -1 do
        local customName = customNames[i]
        if type(customName) == 'string' and customName ~= '' then
            table.insert(hoodAch.Spawns, 1, buildCustomSpawn(customName, zoneID))
        end
    end

    return true
end

-- Auto Remove: uncheck named mobs whose Hunter achievement objective is already complete
local function autoRemoveCompletedNamed()
    if not autoRemoveEnabled or hoodAch.ID <= 0 then return end

    local now = mq.gettime()
    if now < autoRemoveNextCheck then return end
    autoRemoveNextCheck = now + 1000

    local ach = myAch(hoodAch.ID)
    if not ach or not ach() then return end

    for _, spawn in ipairs(hoodAch.Spawns) do
        if not spawn.isCustom and mobCheckboxes[spawn.name] then
            local objectiveName = spawn.originalName or spawn.name
            local objective = ach.Objective(objectiveName)
            if objective and objective() and objective.Completed() then
                mobCheckboxes[spawn.name] = false
                printf('\ayAuto Remove: unchecking \ag%s\ay (achievement already complete)', spawn.name)
            end
        end
    end
end

-- Forward declaration: renderHoodTab uses this before the shared helper is
-- defined alongside the compact-mode widgets.
local toggleHoodNavigation

local function renderHoodTab()
    -- Initialize with first zone's achievement if not already loaded
    if not hasInitialized and #combo_items > 0 then
        hasInitialized = true
        -- Use the same logic as the CZ button
        local exp, zone = helpers.getCurrentZoneData(zoneMap, zone_lists)
        if exp and zone then
            for i, item in ipairs(combo_items) do
                if item == exp then
                    selected_index = i
                    local zones = zone_lists[exp] or {}
                    for j, z in ipairs(zones) do
                        if z.id == zone.id then
                            selected_zone_index = j
                            updateHoodAchievement(zone.id)
                            break
                        end
                    end
                    break
                end
            end
        else
            -- Fallback to first zone if current zone not found
            local group_name = combo_items[1]
            local zones = zone_lists[group_name] or {}
            if #zones > 0 and zones[1].id then
                updateHoodAchievement(zones[1].id)
            end
        end
    end


    -- Column widths are used by both the status bar and the Completed header,
    -- so keep them outside the collapsible toolbar block.
    local windowWidth = select(1, ImGui.GetContentRegionAvail())
    local col1MinWidth = 202
    local col2Width = 70                               -- Increased significantly to handle large distances
    local remainingSpace = windowWidth - col2Width - 20 -- Slightly reduce the padding
    local col1Width = math.max(col1MinWidth, remainingSpace * 0.2)
    local col3Width = remainingSpace - col1Width

    -- Build the visible mob list once; its size drives the auto-fit child height
    local mobsToDraw = {}
    for _, spawn in ipairs(hoodAch.Spawns) do
        if not hideUncheckedMobs or mobCheckboxes[spawn.name] then
            table.insert(mobsToDraw, spawn)
        end
    end
    local rowHeight = math.max(ImGui.GetTextLineHeightWithSpacing(), ImGui.GetFrameHeightWithSpacing())
    local mobListHeight = rowHeight * (#mobsToDraw + 1) + 16

    -- Everything below (down to the Completed header) can be collapsed away
    if not hoodControlsCollapsed then
    -- Expansion selector combo
    ImGui.SetNextItemWidth(190)
    if ImGui.BeginCombo("##:", combo_items[selected_index]) then
        for i, item in ipairs(combo_items) do
            if ImGui.Selectable(item, i == selected_index) then
                selected_index = i
                selected_zone_index = 1
                local zones = zone_lists[item] or {}
                if #zones > 0 and zones[1].id then
                    updateHoodAchievement(zones[1].id)
                end
            end
            if i == selected_index then
                ImGui.SetItemDefaultFocus()
            end
        end
        ImGui.EndCombo()
    end
    ImGui.SameLine(0, 2)

    ImGui.PushStyleColor(ImGuiCol.Button, 0, 0, 0, 0) -- Transparent background
    ImGui.PushStyleColor(ImGuiCol.ButtonHovered, 0.1, 0.1, 0.1, 0.5) -- Slight hover
    ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1) -- Orange color like tabs

    if ImGui.Button('\xef\x80\x93##options_gear') then
        showOptionsWindow = not showOptionsWindow -- Toggle options window
    end

    ImGui.PopStyleColor(3)

    if ImGui.IsItemHovered() then
        ImGui.BeginTooltip()
        ImGui.Text("Toggle Settings Window")
        ImGui.EndTooltip()
    end

    ImGui.SameLine(0, 10)
    -- Set button color based on navigation state
    if navActive then
        ImGui.PushStyleColor(ImGuiCol.Button, 0.8, 0.2, 0.2, 1) -- Red for stop
        ImGui.PushStyleColor(ImGuiCol.Text, 1, 1, 1, 1) -- White text
    else
        ImGui.PushStyleColor(ImGuiCol.Button, 0.2, 0.2, 0.2, 1) -- Gray for go
        ImGui.PushStyleColor(ImGuiCol.Text, 0, 1, 0, 1) -- Green text
    end

    if ImGui.Button((navActive and "STOP" or "Start") .. "##ExecuteAction") then
        toggleHoodNavigation()
    end

    ImGui.PopStyleColor(2) -- Pop button and text colors
    if ImGui.IsItemHovered() then
        ImGui.SetTooltip("Start/Stop navigation to selected mobs")
    end
    -- Zone selector combo
    local currentZoneName = "Select a zone"
    local zones = zone_lists[combo_items[selected_index] or ""] or {}
    if #zones > 0 and selected_zone_index >= 1 and selected_zone_index <= #zones then
        currentZoneName = zones[selected_zone_index].name()
    end

    ImGui.SetNextItemWidth(190)
    if ImGui.BeginCombo("##ZoneCombo", currentZoneName) then
        for i, zone in ipairs(zones) do
            local zoneText = getZoneDisplayName(zone.id)
            if ImGui.Selectable(zoneText, i == selected_zone_index) then
                selected_zone_index = i
                updateHoodAchievement(zone.id)
            end
        end
        ImGui.EndCombo()
    end
    -- Save the current style colors
    ImGui.SameLine(0, 4)
    local buttonTextColor = ImGui.GetStyleColor(ImGuiCol.Text)
    local buttonBgColor = ImGui.GetStyleColor(ImGuiCol.Button)

    -- Set the button colors
    ImGui.PushStyleColor(ImGuiCol.Button, 0xFF000000)        -- Black background
    ImGui.PushStyleColor(ImGuiCol.ButtonHovered, 0xFF333333) -- Dark gray on hover
    ImGui.PushStyleColor(ImGuiCol.ButtonActive, 0xFF555555)  -- Lighter gray when pressed
    ImGui.PushStyleColor(ImGuiCol.Text, 0xFF00FF00)          -- Green text

    -- Store the button state
    local buttonClicked = ImGui.Button("Nav")
    local rightClicked = ImGui.IsItemHovered() and ImGui.IsMouseClicked(1) -- Right mouse button

    -- Handle button clicks
    if buttonClicked or rightClicked then
        local zones = zone_lists[combo_items[selected_index] or ""] or {}
        if #zones > 0 and selected_zone_index >= 1 and selected_zone_index <= #zones then
            local zone = zones[selected_zone_index]
            if rightClicked then
                printf("Telling group to travel to %s (ID: %d)", zone.shortname, zone.id)
                mq.cmdf("/docommand /dgga /travelto %s", zone.shortname)
            else
                printf("Traveling to %s (ID: %d)", zone.shortname, zone.id)
                mq.cmdf("/docommand /travelto %s", zone.shortname)
            end
        end
    end

    -- Tooltip
    local zones = zone_lists[combo_items[selected_index] or ""] or {}
    if #zones > 0 and selected_zone_index >= 1 and selected_zone_index <= #zones then
        local zone = zones[selected_zone_index]
        if ImGui.IsItemHovered() then
            ImGui.BeginTooltip()
            ImGui.Text("Left-click: /travelto %s", zone.shortname)
            ImGui.Text("Right-click: /dgga /travelto %s", zone.shortname)
            ImGui.EndTooltip()
        end
    end
    -- Current Zone button
    ImGui.SameLine()
    ImGui.PushStyleColor(ImGuiCol.Button, 0.2, 0.2, 0.2, 1)
    ImGui.PushStyleColor(ImGuiCol.Text, 0, 1, 0, 1) -- Cyan color
    if ImGui.Button("CZ##CurrentZone") then
        local exp, zone = helpers.getCurrentZoneData(zoneMap, zone_lists)
        if exp and zone then
            for i, item in ipairs(combo_items) do
                if item == exp then
                    selected_index = i
                    local zones = zone_lists[exp] or {}
                    for j, z in ipairs(zones) do
                        if z.id == zone.id then
                            selected_zone_index = j
                            break
                        end
                    end
                    updateHoodAchievement(zone.id)
                    break
                end
            end
        else
            printf("\\ayCurrent zone not found in HunterHood database.")
        end
    end
    if ImGui.IsItemHovered() then
        ImGui.SetTooltip("Change zone selection to your current location")
    end
    ImGui.PopStyleColor(2)
    ImGui.PopStyleColor(4)
    end -- end collapsible toolbar above the Completed header

    -- Display achievement mob list
    if hoodAch.ID > 0 and #hoodAch.Spawns > 0 then
        -- Reduce frame padding to make checkboxes smaller
        ImGui.PushStyleVar(ImGuiStyleVar.FramePadding, 4, 2)

        -- Header col 1: Completed (check status dynamically)
        local completed, total = 0, 0
        if hoodAch.ID > 0 then
            local ach = myAch(hoodAch.ID)
            for _, spawn in ipairs(hoodAch.Spawns) do
                if not spawn.isCustom then
                    total = total + 1
                    if ach and ach() then
                        -- Use the original achievement objective name to check completion
                        local objectiveName = spawn.originalName or spawn.name
                        local objective = ach.Objective(objectiveName)
                        if objective and objective() and objective.Completed() then
                            completed = completed + 1
                        end
                    end
                end
            end
        end

        local completedText = string.format("Completed ( %d/%d )", completed, total)

        -- Size the child to its rows instead of the leftover window height so
        -- the whole window can auto-grow/shrink with the visible mob count.
        ImGui.BeginChild("MobList", 0, mobListHeight, ImGuiChildFlags.Border)

        -- Create a row for the completed text and check all
        ImGui.Columns(2, "##header_columns", false)
        ImGui.SetColumnWidth(0, col1Width)             -- Left side for "Completed" text
        ImGui.SetColumnWidth(1, col2Width + col3Width) -- Right side for "Check All"

        -- Left column: Completed text + add custom NPC button
        ImGui.Text(completedText)
        ImGui.SameLine(0, 6)
        ImGui.PushStyleColor(ImGuiCol.Button, 0, 0, 0, 0)
        ImGui.PushStyleColor(ImGuiCol.ButtonHovered, 0.1, 0.1, 0.1, 0.6)
        ImGui.PushStyleColor(ImGuiCol.ButtonActive, 0.2, 0.2, 0.2, 0.8)
        ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1)
        ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 0)
        if ImGui.Button("+##add_named_npc", 18, 0) then
            customNpcInput = ""
            ImGui.OpenPopup("##add_named_npc_popup")
        end
        ImGui.PopStyleVar()
        ImGui.PopStyleColor(4)
        if ImGui.IsItemHovered() then
            ImGui.SetTooltip("Add a custom NPC to this list (partial names allowed)")
        end

        -- Gold circle toggle: hollow = show all, filled = show only checked mobs
        ImGui.SameLine(0, 4)
        ImGui.PushStyleColor(ImGuiCol.Button, 0, 0, 0, 0)
        ImGui.PushStyleColor(ImGuiCol.ButtonHovered, 0.1, 0.1, 0.1, 0.6)
        ImGui.PushStyleColor(ImGuiCol.ButtonActive, 0.2, 0.2, 0.2, 0.8)
        ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1)
        ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 0)
        local circleIcon = hideUncheckedMobs and '\xef\x84\x91' or '\xef\x84\x8c' -- filled / hollow
        if ImGui.Button(circleIcon .. "##hide_unchecked_mobs", 18, 0) then
            hideUncheckedMobs = not hideUncheckedMobs
        end
        ImGui.PopStyleVar()
        ImGui.PopStyleColor(4)
        if ImGui.IsItemHovered() then
            ImGui.SetTooltip(hideUncheckedMobs and "Show all mobs" or "Show only checked mobs")
        end

        -- Collapse arrow beside the + button: hides the toolbar above this header
        ImGui.SameLine(0, 4)
        ImGui.PushStyleColor(ImGuiCol.Button, 0, 0, 0, 0)
        ImGui.PushStyleColor(ImGuiCol.ButtonHovered, 0.1, 0.1, 0.1, 0.6)
        ImGui.PushStyleColor(ImGuiCol.ButtonActive, 0.2, 0.2, 0.2, 0.8)
        ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1)
        ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 0)
        if ImGui.Button((hoodControlsCollapsed and ">" or "v") .. "##collapse_hood_controls", 18, 0) then
            hoodControlsCollapsed = not hoodControlsCollapsed
        end
        ImGui.PopStyleVar()
        ImGui.PopStyleColor(4)
        if ImGui.IsItemHovered() then
            ImGui.SetTooltip(hoodControlsCollapsed and "Show header controls" or "Hide header controls")
        end

        -- Popup for manually adding a named NPC
        if ImGui.BeginPopup("##add_named_npc_popup") then
            ImGui.TextColored(0.973, 0.741, 0.129, 1, "Add custom NPC")
            ImGui.Separator()
            ImGui.TextDisabled("Partial names allowed (case-insensitive)")
            ImGui.SetNextItemWidth(200)
            if ImGui.IsWindowAppearing() then
                ImGui.SetKeyboardFocusHere()
            end
            local newName, _ = ImGui.InputText("##add_named_npc_input", customNpcInput)
            if newName ~= nil then
                customNpcInput = newName
            end

            local addClicked = ImGui.Button("Add##add_named_npc_confirm")
            ImGui.SameLine()
            local addTargetClicked = ImGui.Button("Add Target##add_named_npc_target")
            ImGui.SameLine()
            if ImGui.Button("Cancel##add_named_npc_cancel") then
                ImGui.CloseCurrentPopup()
            end

            if addClicked then
                if addCustomNamed(hoodAch.zoneID, customNpcInput) then
                    printf('\ayAdded named NPC \ag%s\ay to the Hood list', customNpcInput)
                    customNpcInput = ""
                    ImGui.CloseCurrentPopup()
                else
                    printf('\arCould not add "%s" - name is empty or already in the list', customNpcInput)
                end
            elseif addTargetClicked then
                local target = mq.TLO.Target
                if target() and target.ID() > 0 and target.Type() == "NPC" and not target.Dead() then
                    local targetName = target.CleanName() or target.Name()
                    if targetName and targetName ~= "" and addCustomNamed(hoodAch.zoneID, targetName) then
                        printf('\ayAdded target \ag%s\ay to the Hood list', targetName)
                        ImGui.CloseCurrentPopup()
                    else
                        printf('\arCould not add target "%s" - name is empty or already in the list', targetName or "unknown")
                    end
                else
                    printf('\arCould not add target - no valid NPC target selected')
                end
            end
            ImGui.EndPopup()
        end

        -- Right column: Check All checkbox
        ImGui.NextColumn()
        local allChecked = true
        for _, spawn in ipairs(hoodAch.Spawns) do
            if not mobCheckboxes[spawn.name] then
                allChecked = false
                break
            end
        end
        local newAllChecked = ImGui.Checkbox("##Check All##" .. hoodAch.Name, allChecked)
        if newAllChecked ~= allChecked then
            for _, s in ipairs(hoodAch.Spawns) do
                mobCheckboxes[s.name] = newAllChecked
            end
            printf("%s all mobs in zone: %s", newAllChecked and "Checked" or "Unchecked", hoodAch.Name)
        end

        -- Reset columns for the mob list
        ImGui.Columns(1)
        ImGui.Separator()
        ImGui.Spacing()

        -- Set up columns for the mob list
        ImGui.Columns(3, "##mob_columns_body", false)
        ImGui.SetColumnWidth(0, col1Width)
        ImGui.SetColumnWidth(1, col2Width)
        ImGui.SetColumnWidth(2, col3Width)


        -- Mob rows (mobsToDraw is filtered above for the circle toggle)
        local customToRemove = nil
        for _, spawn in ipairs(mobsToDraw) do
            -- Column 1: completion + name (check status dynamically)
            local isCompleted = false
            if not spawn.isCustom and hoodAch.ID > 0 then
                local ach = myAch(hoodAch.ID)
                if ach and ach() then
                    -- Use the original achievement objective name to check completion
                    local objectiveName = spawn.originalName or spawn.name
                    local objective = ach.Objective(objectiveName)
                    if objective and objective() then
                        isCompleted = objective.Completed() or false
                    end
                end
            end

            if isCompleted then
                ImGui.DrawTextureAnimation(done, 15, 15)
            else
                ImGui.DrawTextureAnimation(notDone, 15, 15)
            end
            ImGui.SameLine(0, 5)

            -- Get PH count and display it. Custom entries are partial-name
            -- patterns, so show how many live NPCs currently match instead.
            local phs = {}
            local totalSpawned = 0
            local phCounts = {}
            local customMatches = nil

            if spawn.isCustom then
                customMatches = helpers.findMatchingSpawns(spawn.name, hoodAch.zoneID)
                totalSpawned = #customMatches
            else
                -- First try with the exact name
                local rawPhs = ph_list.getPlaceholders(spawn.name, hoodAch.zoneID)

                -- If no placeholders found, try with the mapped name
                if (not rawPhs or #rawPhs == 0) and nameMap[spawn.name] then
                    rawPhs = ph_list.getPlaceholders(nameMap[spawn.name], hoodAch.zoneID) or {}
                end

                -- Fallback: Try the same method as the tooltip
                if (not rawPhs or #rawPhs == 0) then
                    local allZoneMobs = ph_list.getNamedMobsInZone(hoodAch.zoneID)
                    if allZoneMobs and type(allZoneMobs) == "table" then
                        local normalizedTarget = helpers.normalizeName(spawn.name)
                        for _, mobName in ipairs(allZoneMobs) do
                            if helpers.normalizeName(mobName) == normalizedTarget then
                                rawPhs = ph_list.getPlaceholders(mobName, hoodAch.zoneID)
                                if type(rawPhs) ~= "table" then
                                    rawPhs = {}
                                end
                                break
                            end
                        end
                    end
                end

                -- Process the placeholders we found
                for _, ph in ipairs(rawPhs or {}) do
                    table.insert(phs, ph)
                end

                for _, ph in ipairs(phs) do
                    local phID = helpers.findSpawn(ph, nameMap)
                    if phID > 0 then
                        local phSpawn = mq.TLO.Spawn(phID)
                        if phSpawn() and not phSpawn.Dead() then
                            local cleanName = phSpawn.CleanName() or ph
                            -- Use SpawnCount with exact matching to get the real count
                            local count = mq.TLO.SpawnCount('npc ="' .. cleanName .. '"')() or 0
                            if count > 0 then
                                phCounts[cleanName] = count
                                totalSpawned = totalSpawned + count
                            end
                        end
                    end
                end
            end

            -- Display PH count (always show for consistent spacing)
            ImGui.SameLine()
            ImGui.SetWindowFontScale(0.9)
            -- Use lime green for spawned PHs, grey for none
            if totalSpawned > 0 then
                ImGui.PushStyleColor(ImGuiCol.Text, 0.0, 0.95, 0.0, 1) -- Lime green color
            else
                ImGui.PushStyleColor(ImGuiCol.Text, 0.5, 0.5, 0.5, 1) -- Grey color
            end
            ImGui.Text(string.format("%d", totalSpawned))
            ImGui.PopStyleColor()
            ImGui.SetWindowFontScale(1.0)
            ImGui.SameLine()

            local isSpawned
            if spawn.isCustom then
                isSpawned = customMatches and #customMatches > 0
            else
                isSpawned = mq.TLO.SpawnCount("npc " .. spawn.name)() > 0
            end
            if isSpawned then
                ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1)
            else
                ImGui.PushStyleColor(ImGuiCol.Text, 0.5, 0.5, 0.5, 1)
            end

            ImGui.PushID("mob_" .. tostring(spawn.id or 0) .. "_" .. spawn.name)
            -- Leave room for the remove button on custom entries
            local nameWidth = 0
            if spawn.isCustom then
                local availW = ImGui.GetContentRegionAvail()
                nameWidth = math.max(availW - 22, 60)
            end
            local selected = ImGui.Selectable(spawn.name, false, ImGuiSelectableFlags.AllowDoubleClick, nameWidth, 0)

            -- Handle right-click targeting
            if ImGui.IsItemClicked(1) then -- Right click (button 1)
                if spawn.isCustom then
                    local nearest = helpers.findNearestMatchingSpawn(spawn.name, hoodAch.zoneID)
                    if nearest then
                        mq.cmd('/target id ' .. nearest.ID())
                        printf('\a#f8bd21Targeted matching NPC: %s (ID: %d)',
                            nearest.CleanName() or spawn.name, nearest.ID())
                    else
                        printf('\arNo live NPCs matching %s in zone', spawn.name)
                    end
                else
                    helpers.targetMobOrPH(spawn.name, hoodAch.zoneID, nameMap)
                end
            end
            if selected and ImGui.IsMouseDoubleClicked(0) then
                if spawn.isCustom then
                    -- Custom patterns have no PH list; navigate to the
                    -- nearest live NPC whose name matches the pattern.
                    local nearest, distance = helpers.findNearestMatchingSpawn(spawn.name, hoodAch.zoneID)
                    if nearest then
                        mq.cmdf('/nav id %d log=error', nearest.ID())
                        printf('\ayMoving to \ag%s\ay (matches \ag%s\ay, %.1f away)',
                            nearest.CleanName() or spawn.name, spawn.name, distance or 0)
                    else
                        printf('\arNo live NPCs matching \ag%s\ar in zone', spawn.name)
                    end
                else
                    -- First check if the named mob is up
                    local spawnID = helpers.findSpawn(spawn.name, nameMap)
                    if spawnID > 0 then
                        mq.cmdf('/nav id %d log=error', spawnID)
                        printf('\ayMoving to \ag%s', spawn.name)
                    else
                        -- Named mob not up, try to find a placeholder
                        local phList = require("Hunterhood.ph_list")
                        local placeholders = phList.getPlaceholders(spawn.name, hoodAch.zoneID)
                        local nearestPh = nil
                        local minDist = math.huge

                        if placeholders and #placeholders > 0 then
                            for _, phName in ipairs(placeholders) do
                                local phID = helpers.findSpawn(phName, nameMap)
                                if phID > 0 then
                                    local phSpawn = mq.TLO.Spawn(phID)
                                    if phSpawn() and not phSpawn.Dead() then
                                        local dist = phSpawn.Distance3D() or math.huge
                                        if dist < minDist then
                                            minDist = dist
                                            nearestPh = phSpawn
                                        end
                                    end
                                end
                            end

                            if nearestPh then
                                mq.cmdf('/nav id %d log=error', nearestPh.ID())
                                printf('\ayNamed \ag%s\ay not up, moving to nearest PH: \ag%s', spawn.name,
                                    nearestPh.CleanName() or "unknown")
                            else
                                printf('\arNo placeholders found for \ag%s\ar in zone', spawn.name)
                            end
                        else
                            printf('\arNo placeholders found for \ag%s\ar in zone', spawn.name)
                        end
                    end
                end
            end
            ImGui.PopID()
            ImGui.PopStyleColor()

            -- Tooltip for PH info (custom entries show live pattern matches)
            if ImGui.IsItemHovered() then
                if spawn.isCustom then
                    local rows, total = getCustomTooltipRows(hoodAch.zoneID, spawn.name)
                    if total > 0 then
                        ImGui.BeginTooltip()
                        ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1)
                        ImGui.Text(("Matching NPCs for %s (x%d):"):format(spawn.name, total))
                        for _, row in ipairs(rows) do
                            ImGui.BulletText(row.name)
                            if row.distance then
                                ImGui.SameLine(0, 2)
                                ImGui.PushStyleColor(ImGuiCol.Text, 0.0, 0.95, 0.0, 1)
                                ImGui.Text(("[%.0f]"):format(row.distance))
                                ImGui.PopStyleColor()
                            end
                        end
                        if total > #rows then
                            ImGui.TextDisabled(("... and %d more"):format(total - #rows))
                        end
                        ImGui.PopStyleColor()
                        ImGui.EndTooltip()
                    else
                        ImGui.BeginTooltip()
                        ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1)
                        ImGui.Text(("No live NPCs matching %s"):format(spawn.name))
                        ImGui.TextDisabled("Case-insensitive partial name")
                        ImGui.PopStyleColor()
                        ImGui.EndTooltip()
                    end
                else
                local phList = require("Hunterhood.ph_list")
                local normalizedSpawnName = helpers.normalizeName(spawn.name)

                -- Get placeholders for this spawn in the current zone
                local placeholders = phList.getPlaceholders(spawn.name, hoodAch.zoneID)

                -- Ensure placeholders is a table
                if not placeholders or type(placeholders) ~= "table" then
                    placeholders = {}
                end

                if #placeholders == 0 then
                    local allZoneMobs = phList.getNamedMobsInZone(hoodAch.zoneID)
                    if allZoneMobs and type(allZoneMobs) == "table" then
                        local normalizedTarget = helpers.normalizeName(spawn.name)
                        for _, mobName in ipairs(allZoneMobs) do
                            if helpers.normalizeName(mobName) == normalizedTarget then
                                placeholders = phList.getPlaceholders(mobName, hoodAch.zoneID)
                                if type(placeholders) ~= "table" then
                                    placeholders = {}
                                end
                                break
                            end
                        end
                    end
                end

                local spawnedPHs = {} -- This will be an array of {name, count} tables
                local phSeen = {}     -- This will help us track which PHs we've already counted
                local nearestPHDistance = math.huge
                local nearestPHName = ""

                for _, phName in ipairs(placeholders) do
                    local phID = helpers.findSpawn(phName, nameMap)
                    if phID > 0 then
                        local phSpawn = mq.TLO.Spawn(phID)
                        if phSpawn() and not phSpawn.Dead() then
                            local cleanName = phSpawn.CleanName() or phName
                            local distance = phSpawn.Distance3D() or math.huge

                            -- Track nearest PH
                            if distance < nearestPHDistance then
                                nearestPHDistance = distance
                                nearestPHName = cleanName
                            end

                            if not phSeen[cleanName] then
                                phSeen[cleanName] = true
                                -- Count all instances of this PH in the zone
                                local count = mq.TLO.SpawnCount('npc ="' .. cleanName .. '"')() or 0
                                if count > 0 then
                                    table.insert(spawnedPHs, {
                                        name = cleanName,
                                        count = count
                                    })
                                end
                            end
                        end
                    end
                end

                if #placeholders > 0 or #spawnedPHs > 0 then
                    ImGui.BeginTooltip()
                    ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1)
                    ImGui.Text("PH(s) for " .. spawn.name .. ":")
                    if #spawnedPHs > 0 then
                        local totalSpawned = 0
                        for _, ph in ipairs(spawnedPHs) do
                            totalSpawned = totalSpawned + ph.count
                        end
                        ImGui.Text(string.format("\nCurrently spawned (x%d):", totalSpawned))
                        for _, ph in ipairs(spawnedPHs) do
                            local displayText = string.format("%s (x%d)", ph.name, ph.count)
                            -- Add distance for nearest PH in lime green
                            if ph.name == nearestPHName and nearestPHDistance < math.huge then
                                ImGui.BulletText(displayText)
                                ImGui.SameLine(0, 2)
                                ImGui.PushStyleColor(ImGuiCol.Text, 0.0, 0.95, 0.0, 1) -- Lime green color
                                ImGui.Text(string.format("[%.0f]", nearestPHDistance))
                                ImGui.PopStyleColor()
                            else
                                ImGui.BulletText(displayText)
                            end
                        end
                    end
                    if #placeholders > 0 then
                        ImGui.Text("\nPossible Placeholders:")
                        for _, ph in ipairs(placeholders) do
                            ImGui.BulletText(ph)
                        end
                    end
                    ImGui.PopStyleColor()
                    ImGui.EndTooltip()
                end
                end
            end

            -- Custom entries get a small remove button to the right of the name
            if spawn.isCustom then
                ImGui.SameLine(0, 2)
                ImGui.PushID("remove_custom_" .. spawn.name)
                ImGui.PushStyleColor(ImGuiCol.Button, 0, 0, 0, 0)
                ImGui.PushStyleColor(ImGuiCol.ButtonHovered, 0.5, 0.1, 0.1, 0.6)
                ImGui.PushStyleColor(ImGuiCol.ButtonActive, 0.7, 0.1, 0.1, 1)
                ImGui.PushStyleColor(ImGuiCol.Text, 0.9, 0.3, 0.3, 1)
                ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 0)
                if ImGui.Button("x", 16, 0) then
                    customToRemove = spawn.name
                end
                ImGui.PopStyleVar()
                ImGui.PopStyleColor(4)
                ImGui.PopID()
                if ImGui.IsItemHovered() then
                    ImGui.SetTooltip("Remove " .. spawn.name .. " from this list")
                end
            end

            ImGui.NextColumn()

            -- Column 2: checkbox
            local state = mobCheckboxes[spawn.name]
            local newState = ImGui.Checkbox("##" .. spawn.name, state)
            mobCheckboxes[spawn.name] = newState
            ImGui.NextColumn()

            -- Column 3: action buttons
            ImGui.BeginGroup()
            ImGui.PushStyleColor(ImGuiCol.Button, 0, 0, 0, 1)
            ImGui.PushStyleColor(ImGuiCol.Text, 0, 1, 0, 1)
            -- PH1/PH2 buttons removed - placeholder functionality
            ImGui.PopStyleColor(2)
            ImGui.EndGroup()
            ImGui.NextColumn()
        end

        -- Remove after the row loop so ipairs is not disturbed mid-iteration
        if customToRemove then
            removeCustomNamed(hoodAch.zoneID, customToRemove)
            printf('\ayRemoved named NPC \ag%s\ay from the Hood list', customToRemove)
        end

        -- Restore original style
        ImGui.PopStyleVar()

        ImGui.Columns(1)
        ImGui.EndChild()
    else
        ImGui.BeginChild("MobList", 0, 50, ImGuiChildFlags.Border)
        ImGui.Text("No hunter achievement found for this zone.")
        ImGui.EndChild()
    end
end

-- Hood status readouts (PC count, invis flags, nav distance). Drawn beside the
-- Hood tab in normal mode, and at the top of the window in compact mode. The
-- clickable /who icon is intentionally omitted.
local function drawHoodStatusCompact()
    local pcs = mq.TLO.SpawnCount('pc')() - mq.TLO.SpawnCount('group pc')()
    local nonGuildCount = helpers.checkNonGuildInRange(panicRange)
    local countText = tostring(pcs) .. " (" .. tostring(nonGuildCount) .. ")"
    if pcs > 50 then
        ImGui.TextColored(0.95, 0.05, 0.05, 1, countText)
    elseif pcs > 25 then
        ImGui.TextColored(0.95, 0.95, 0.05, 1, countText)
    elseif pcs > 0 then
        ImGui.TextColored(0.05, 0.95, 0.05, 1, countText)
    else
        ImGui.TextColored(0.6, 0.6, 0.6, 1, countText)
    end

    ImGui.SameLine(0, 4)
    ImGui.TextDisabled('|')

    if mq.TLO.Group() ~= nil then
        for i = 0, mq.TLO.Group.Members() do
            local member = mq.TLO.Group.Member(i)
            if member.Present() and not member.Mercenary() then
                ImGui.SameLine(0, 3)
                if not member.Invis() then
                    ImGui.TextColored(0.0, 0.95, 0.0, 1, 'F' .. (i + 1))
                else
                    ImGui.TextColored(0.5, 0.5, 0.5, 1, 'F' .. (i + 1))
                end
            end
        end
    elseif not mq.TLO.Me.Invis() then
        ImGui.SameLine(0, 4)
        ImGui.TextColored(0.0, 0.95, 0.0, 1, 'F1')
    end

    -- Nav distance is the last item on the full status line too
    if mq.TLO.Navigation.Active() and currentNavTarget and currentNavTarget() then
        local dist = currentNavTarget.Distance3D() or 0
        if dist > 0 then
            ImGui.SameLine(0, 5)
            ImGui.TextDisabled('|')
            ImGui.SameLine(0, 5)
            if dist > 500 then
                ImGui.TextColored(1.0, 0.2, 0.2, 1, ('%.0f'):format(dist))
            elseif dist > 150 then
                ImGui.TextColored(0.95, 0.5, 0.0, 1, ('%.0f'):format(dist))
            else
                ImGui.TextColored(0.0, 0.95, 0.0, 1, ('%.0f'):format(dist))
            end
        end
    end
end

-- Shared Hood body styling for both the tabbed and compact views.
local function drawHoodTabContents()
    ImGui.PushStyleColor(ImGuiCol.FrameBg, 0, 0, 0, 1)
    ImGui.PushStyleColor(ImGuiCol.FrameBgHovered, 0.1, 0.1, 0.1, 1)
    ImGui.PushStyleColor(ImGuiCol.FrameBgActive, 0.2, 0.2, 0.2, 1)
    ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1)
    ImGui.PushStyleColor(ImGuiCol.Border, 0.973, 0.741, 0.129, 1)
    ImGui.PushStyleColor(ImGuiCol.PopupBg, 0, 0, 0, 0.95)
    ImGui.PushStyleColor(ImGuiCol.HeaderHovered, 0.33, 0.33, 0.33, 0.5)
    ImGui.PushStyleColor(ImGuiCol.HeaderActive, 0.0, 0.66, 0.33, 0.5)
    ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 1.5)

    renderHoodTab()

    ImGui.PopStyleVar(1)
    ImGui.PopStyleColor(8)
end

-- Shared start/stop logic for the full toolbar button and the compact circle.
toggleHoodNavigation = function()
    if navActive then
        navActive = false
        stopButtonClicked = true -- Mark that stop was intentional
        wasNavActiveBeforeStop = false -- Don't auto-resume on button click
        autoResumeTime = 0
        helpers.hideReferenceCircle()
        navCoroutine = nil
        mq.cmd("/nav stop")
        printf("\ayStopped navigation")
        return
    end

    local hasCheckedMobs = false
    if hoodAch.ID > 0 and #hoodAch.Spawns > 0 then
        for _, spawn in ipairs(hoodAch.Spawns) do
            if mobCheckboxes[spawn.name] then
                hasCheckedMobs = true
                break
            end
        end
    end

    if not hasCheckedMobs then
        printf("\arNo mobs selected for navigation!")
        return
    end

    -- Reset auto resume flags when manually starting
    wasNavActiveBeforeStop = false
    autoResumeTime = 0
    stopButtonClicked = false

    if useInvis and helpers.groupNeedsInvis() then
        printf("\ayGroup members need invisibility, casting...")
        mq.cmd("/squelch /noparse /docommand /dgza /alt act 231")
    end

    navActive = true
    -- Capture current position as static reference point
    referenceX = mq.TLO.Me.X() or 0
    referenceY = mq.TLO.Me.Y() or 0
    referenceZ = mq.TLO.Me.Z() or 0
    -- Show reference circle when navigation starts
    helpers.showReferenceCircle(referenceX, referenceY, referenceZ, pullRadius)
    navCoroutine = navigateToTargets(hoodAch, mobCheckboxes, nameMap)
    printf("\ayStarted navigation to selected mobs")
end

-- Filled green = start available, filled red = running (click to stop).
local function drawHoodNavToggleCircle()
    local circleIcon = '\xef\x84\x91'
    ImGui.PushStyleColor(ImGuiCol.Button, 0, 0, 0, 0)
    ImGui.PushStyleColor(ImGuiCol.ButtonHovered, 0.1, 0.1, 0.1, 0.6)
    ImGui.PushStyleColor(ImGuiCol.ButtonActive, 0.2, 0.2, 0.2, 0.8)
    if navActive then
        ImGui.PushStyleColor(ImGuiCol.Text, 0.90, 0.15, 0.15, 1)
    else
        ImGui.PushStyleColor(ImGuiCol.Text, 0.10, 0.90, 0.20, 1)
    end
    ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 0)

    if ImGui.Button(circleIcon .. "##compact_nav_toggle", 18, 0) then
        toggleHoodNavigation()
    end

    ImGui.PopStyleVar()
    ImGui.PopStyleColor(4)
    if ImGui.IsItemHovered() then
        ImGui.SetTooltip(navActive and "Stop navigation" or "Start navigation to selected mobs")
    end
end


local function HunterHUD()
    if ShowUI then
        ImGui.PushStyleColor(ImGuiCol.WindowBg, 0, 0, 0, 0.66)

        -- Use different window flags based on active tab
        local activeWindowFlags = (currentTab == "Hood") and HoodWindowFlags or WindowFlags

        -- The Hood tab auto-fits its mob list; pin the width so columns stay aligned
        if currentTab == "Hood" then
            ImGui.SetNextWindowSizeConstraints(280, 80, 280, 2000)
        end

        Open, _ = ImGui.Begin('HunterHUD', Open, activeWindowFlags)

        -- Save Hood tab size when it's active
        if currentTab == "Hood" then
            hoodWindowSize.width = ImGui.GetWindowWidth()
            hoodWindowSize.height = ImGui.GetWindowHeight()
        end

        ImGui.PopStyleColor()

        if hoodControlsCollapsed and currentTab == "Hood" then
            -- Compact Hood mode: no tab buttons at all. Only the status
            -- readouts and the Hood mob list remain. The > arrow in the list
            -- header restores the tabs.
            drawHoodStatusCompact()

            -- Start/stop circle pinned to the far right of the compact top row
            ImGui.SameLine()
            local navCircleWidth = 18
            ImGui.SetCursorPosX(ImGui.GetCursorPosX() + ImGui.GetContentRegionAvail() - navCircleWidth)
            drawHoodNavToggleCircle()

            ImGui.Separator()
            drawHoodTabContents()
        else
            local hoodTabRightX, hoodTabTopY = nil, nil

            if ImGui.BeginTabBar("HunterHUDTabs") then
                ImGui.PushStyleColor(ImGuiCol.Tab, 0, 0, 0, 1)              -- inactive tab bg
                ImGui.PushStyleColor(ImGuiCol.TabActive, 0, 0, 0, 1)        -- active tab bg
                ImGui.PushStyleColor(ImGuiCol.TabHovered, 0.1, 0.1, 0.1, 1) -- hovered tab bg
                ImGui.PushStyleColor(ImGuiCol.TabUnfocused, 0, 0, 0, 1)
                ImGui.PushStyleColor(ImGuiCol.TabUnfocusedActive, 0, 0, 0, 1)
                ImGui.PushStyleColor(ImGuiCol.Text, 0.973, 0.741, 0.129, 1)   -- orange text
                ImGui.PushStyleColor(ImGuiCol.Border, 0.973, 0.741, 0.129, 1) -- orange border
                ImGui.PushStyleColor(ImGuiCol.BorderShadow, 0, 0, 0, 0)       -- clean border (no shadow)

                -- ensure borders are visible
                ImGui.PushStyleVar(ImGuiStyleVar.FrameBorderSize, 1.5)

                -- Hunter tab
                if ImGui.BeginTabItem("Hunter") then
                    lastTab = currentTab
                    currentTab = "Hunter"
                    RenderTitle()
                    if curHunterAch.ID then
                        RenderHunter()
                    end
                    InfoLine()
                    ImGui.EndTabItem()
                end

                -- Hood tab
                if ImGui.BeginTabItem("Hood") then
                    -- Remember the tab button's rect so status can sit beside it
                    hoodTabRightX = select(1, ImGui.GetItemRectMax())
                    hoodTabTopY = select(2, ImGui.GetItemRectMin())

                    -- Add right-click context menu for the Hood tab
                    if ImGui.BeginPopupContextItem('hood_tab_popup') then
                        hoodPopupmenu()
                    end

                    lastTab = currentTab
                    currentTab = "Hood"

                    drawHoodTabContents()
                    ImGui.EndTabItem()
                end

                -- Status readouts live beside the Hood tab in non-compact mode;
                -- they were removed from the tab body.
                if currentTab == "Hood" and hoodTabRightX then
                    ImGui.SetCursorScreenPos(hoodTabRightX + 12, hoodTabTopY + 3)
                    drawHoodStatusCompact()
                end

                ImGui.PopStyleVar(1)
                ImGui.PopStyleColor(8)

                ImGui.EndTabBar()
            end
        end

        ImGui.End()
    end

    -- Non-guild player detection and sound - runs regardless of which tab is active
    local nonGuildCount = helpers.checkNonGuildInRange(panicRange)

    -- Play sound only if sound is enabled and count changes
    if panicSoundEnabled and nonGuildCount > 0 and nonGuildCount ~= lastNonGuildCount then
        helpers.playSound("panic.wav")
    end

    -- Trigger panic if enabled and non-guild detected, but only when no mobs on xtarget
    if panicEnabled and nonGuildCount > 0 and not panicTriggered then
        -- Check if any mobs are on xtarget
        local xtargetCount = mq.TLO.Me.XTarget() or 0
        local hasMobsOnXTarget = false

        for i = 1, xtargetCount do
            local target = mq.TLO.Me.XTarget(i)
            if target() and target.ID() > 0 then
                local spawn = mq.TLO.Spawn(target.ID())
                if spawn() and not spawn.Dead() and spawn.Type() ~= "PC" then
                    hasMobsOnXTarget = true
                    break
                end
            end
        end

        -- Only trigger panic if no mobs are on xtarget
        if not hasMobsOnXTarget then
            triggerPanic()
        end
    end

    -- Reset panic trigger when panic is re-enabled (after auto-uncheck)
    if panicEnabled and panicTriggered then
        panicTriggered = false
        panicCoroutine = nil -- Stop any ongoing invisibility coroutine
        printf("\ayPanic mode reset - Ready to trigger again.")
    end

    lastNonGuildCount = nonGuildCount

    -- Render the options window if it's open
    RenderOptionsWindow()
end

local function bind_hh(cmd)
    local VividOrange = '\a#f8bd21'
    local DarkOrange  = '\a#b08d42'

    if cmd == nil then
        if ShowUI then
            printf('%sHiding HunterHUD', VividOrange)
            ShowUI = false
        else
            printf('%sShowing HunterHUD', VividOrange)
            ShowUI = true
        end
    elseif cmd == 'stop' then
        printf('%sHunterHUD Ended', VividOrange)
        Open = false
    else
        printf('%sHunterHUD usage:', VividOrange)
        printf('%s/hh %sToggles showing and hiding HunterHud', VividOrange, DarkOrange)
        printf('%s/hh stop %sStop HunterHUD', VividOrange, DarkOrange)
    end

    return
end

mq.imgui.init('hunterhud', HunterHUD)
mq.bind('/hh', bind_hh)

while Open do
    local currentZone = mq.TLO.Zone.ID() -- Get current zone ID directly from MQ
    if oldZone ~= currentZone then
        myZone = currentZone             -- Update myZone with the current zone
        updateHunterTab()
        oldZone = currentZone
    end

    -- Auto Remove completed named mobs from the active checklist
    autoRemoveCompletedNamed()

    -- Get current MQ navigation status
    local currentMQNavActive = mq.TLO.Navigation.Active() or false

    -- Arriving at the target or entering combat is not a movement break.
    -- Re-navigating there would stomp the stick/face routine, so cancel any
    -- pending resume as soon as we're engaged.
    if wasNavActiveBeforeStop and engagedWithNavTarget() then
        wasNavActiveBeforeStop = false
        autoResumeTime = 0
    end

    -- Detect navigation that stopped before combat (manual movement/interrupt).
    -- Scripted /nav stops and the UI stop button are intentional and never resume.
    if previousMQNavActive and not currentMQNavActive and navActive and
        not stopButtonClicked and not intentionalNavStop and not engagedWithNavTarget() then
        wasNavActiveBeforeStop = true
        autoResumeTime = os.clock() + 5.0
        printf("\ayNavigation stopped before combat - auto-resume in 5 seconds")
    end

    -- Update previous navActive state
    previousNavActive = navActive
    previousMQNavActive = currentMQNavActive
    stopButtonClicked = false -- Reset stop button flag after checking
    intentionalNavStop = false -- Reset scripted stop flag after checking

    -- Update navigation coroutine
    if navCoroutine and coroutine.status(navCoroutine) ~= "dead" then
        local success, err = coroutine.resume(navCoroutine)
        if not success then
            printf("\arNavigation error: %s", tostring(err))
            navActive = false
            wasNavActiveBeforeStop = false -- Disable auto resume on error
            autoResumeTime = 0
        end
    end

    -- Update panic invisibility process
    if panicInvisActive then
        local currentTime = os.clock()

        -- Check if it's time for next action
        if currentTime >= panicInvisNextAction then
            if panicInvisState == "casting" then
                -- Cast invisibility
                panicInvisAttempts = panicInvisAttempts + 1
                printf("\ayGroup needs invisibility - casting... (Attempt %d/5)", panicInvisAttempts)
                mq.cmd("/squelch /noparse /docommand /dgza /alt act 231")
                mq.cmd("/squelch /alt act 231")

                if panicInvisAttempts >= 5 then
                    printf("\arFailed to ensure group is invisible after 5 attempts")
                    panicInvisActive = false
                else
                    -- Schedule retry check
                    panicInvisNextAction = currentTime + 5.0
                    panicInvisState = "retrying"
                end
            elseif panicInvisState == "retrying" then
                -- Check if invisibility worked
                if helpers.groupNeedsInvis() then
                    -- Still need invis, cast again
                    printf("\ayGroup needs invisibility - casting... (Attempt %d/5)", panicInvisAttempts + 1)
                    mq.cmd("/squelch /noparse /docommand /dgza /alt act 231")
                    mq.cmd("/squelch /alt act 231")

                    panicInvisAttempts = panicInvisAttempts + 1
                    if panicInvisAttempts >= 5 then
                        printf("\arFailed to ensure group is invisible after 5 attempts")
                        panicInvisActive = false
                    else
                        -- Schedule another retry
                        panicInvisNextAction = currentTime + 5.0
                    end
                else
                    printf("\ayGroup is now invisible, panic complete")
                    panicInvisActive = false
                end
            end
        end
    end

    -- Auto resume logic. Only applies to stops that happened before combat;
    -- once engaged we leave the existing stick/face coroutine alone.
    if autoResumeEnabled and wasNavActiveBeforeStop then
        local currentTime = os.clock()
        if currentTime >= autoResumeTime then
            if engagedWithNavTarget() then
                -- Combat/arrival happened while the timer was pending.
                wasNavActiveBeforeStop = false
                autoResumeTime = 0
            else
                -- Check if any mobs are selected first
                local hasCheckedMobs = false
                if hoodAch.ID > 0 and #hoodAch.Spawns > 0 then
                    for _, spawn in ipairs(hoodAch.Spawns) do
                        if mobCheckboxes[spawn.name] then
                            hasCheckedMobs = true
                            break
                        end
                    end
                end

                if hasCheckedMobs then
                    -- Check if group needs invisibility before starting navigation
                    if useInvis and helpers.groupNeedsInvis() then
                        printf("\ayGroup members need invisibility, casting...")
                        mq.cmd("/squelch /noparse /docommand /dgza /alt act 231")
                    end

                    local haveLiveNavTarget = currentNavTarget and currentNavTarget() and
                        not currentNavTarget.Dead() and (currentNavTarget.ID() or 0) > 0
                    if navActive and navCoroutine and coroutine.status(navCoroutine) ~= 'dead' and haveLiveNavTarget then
                        -- Preserve the existing combat/target state and only restart
                        -- movement. A new coroutine would reset lastStickTime and
                        -- engagedTarget, then re-nav over the active /stick.
                        mq.cmdf('/nav id %d log=error', currentNavTarget.ID())
                        printf('\ayAuto-resumed navigation to \ag%s', currentNavTarget.CleanName() or 'target')
                    else
                        navActive = true
                        -- Capture current position as static reference point
                        referenceX = mq.TLO.Me.X() or 0
                        referenceY = mq.TLO.Me.Y() or 0
                        referenceZ = mq.TLO.Me.Z() or 0
                        -- Show reference circle when navigation starts
                        helpers.showReferenceCircle(referenceX, referenceY, referenceZ, pullRadius)
                        navCoroutine = navigateToTargets(hoodAch, mobCheckboxes, nameMap)
                        printf("\ayAuto-resumed navigation to selected mobs")
                    end
                    wasNavActiveBeforeStop = false -- Reset the flag
                    autoResumeTime = 0
                else
                    wasNavActiveBeforeStop = false -- Reset if no mobs selected
                    autoResumeTime = 0
                end
            end
        end
    end

    mq.delay(100)
end
