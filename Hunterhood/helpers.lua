-- v1.16
local mq = require 'mq'
local BL = require("biggerlib")

-- Guild names can arrive as "Unknown Guild" when the client hasn't synced the
-- guild name yet. Remember every valid name we see for a character so later
-- passes can fall back to it. Spawn TLOs don't expose GuildID in Lua, so the
-- cache is keyed by server .. ':' .. CleanName.
local GUILD_CACHE_FILE = string.format('%s/HunterHood-GuildCache.lua', mq.configDir)
local GUILD_CACHE_SAVE_MS = 2000
local GUILD_MISS_RETRY_MS = 1000
local guildMissCache = {}
local guildCacheDirty = false
local lastGuildCacheSave = 0
local serverName = ''

local function readGuildCacheFile()
    local file = io.open(GUILD_CACHE_FILE, 'r')
    if not file then return nil end
    file:close()
    local ok, saved = pcall(mq.unpickle, GUILD_CACHE_FILE)
    if ok and type(saved) == 'table' then return saved end
    local okDofile, loaded = pcall(dofile, GUILD_CACHE_FILE)
    if okDofile and type(loaded) == 'table' then return loaded end
    return nil
end

local guildCache = readGuildCacheFile() or {}

local function isUnknownGuild(guild)
    if type(guild) ~= 'string' then return true end
    local normalized = guild:lower():gsub('[^%a]', '')
    return normalized == '' or normalized == 'unknown' or normalized == 'unknownguild'
end

-- Multiple EQ clients can run HunterHood against the same cache file. Before
-- writing our snapshot, merge in any entries another client learned that we
-- don't have. Our own values win on conflict since they reflect newer sightings.
local function mergeDiskGuildCache()
    local disk = readGuildCacheFile()
    if not disk then return end
    for key, guild in pairs(disk) do
        if type(key) == 'string' and type(guild) == 'string'
            and not isUnknownGuild(guild) and guildCache[key] == nil then
            guildCache[key] = guild
        end
    end
end

local function saveGuildCache()
    if not guildCacheDirty then return end
    local now = mq.gettime()
    if (now - lastGuildCacheSave) < GUILD_CACHE_SAVE_MS then return end
    mergeDiskGuildCache()
    lastGuildCacheSave = now
    if pcall(mq.pickle, GUILD_CACHE_FILE, guildCache) then
        guildCacheDirty = false
    end
end

local function guildCacheKey(name)
    if serverName == '' then
        local ok, s = pcall(function() return mq.TLO.EverQuest.Server() end)
        serverName = (ok and s) or ''
    end
    return serverName .. ':' .. tostring(name)
end

local function rememberGuild(name, guild)
    if type(name) ~= 'string' or name == '' or isUnknownGuild(guild) then return end
    local key = guildCacheKey(name)
    guildMissCache[key] = nil
    if guildCache[key] ~= guild then
        guildCache[key] = guild
        guildCacheDirty = true
        saveGuildCache()
    end
end

local function guildFromSpawn(spawn)
    if not spawn or not spawn() then return nil end
    local ok, guild = pcall(function() return spawn.Guild() end)
    return ok and not isUnknownGuild(guild) and guild or nil
end

-- Resolve a spawn's guild name, trying fresh TLO lookups and the persisted
-- per-character cache before giving up. Learns valid names on every pass.
local function resolveGuild(spawn)
    if not spawn or not spawn() then return nil end

    local okName, name = pcall(function() return spawn.CleanName() or spawn.Name() end)
    name = okName and name or nil
    local okRawName, rawName = pcall(function() return spawn.Name() end)
    rawName = okRawName and rawName or name

    local guild = guildFromSpawn(spawn)
    if guild then
        rememberGuild(name or rawName, guild)
        return guild
    end

    -- Avoid repeating the expensive TLO fallback searches every frame when
    -- guild info still hasn't synced; retry once a second.
    local cacheKey = name and guildCacheKey(name) or nil
    if cacheKey then
        local lastMiss = guildMissCache[cacheKey]
        if lastMiss and (mq.gettime() - lastMiss) < GUILD_MISS_RETRY_MS then
            local cached = guildCache[cacheKey]
            return cached and not isUnknownGuild(cached) and cached or nil
        end
    end

    local okID, id = pcall(function() return spawn.ID() end)
    if okID and id then
        local fresh = mq.TLO.Spawn(id)
        guild = guildFromSpawn(fresh)
        if guild then
            rememberGuild(name or rawName, guild)
            return guild
        end
    end

    if rawName then
        local byName = mq.TLO.Spawn('pc ' .. rawName)
        guild = guildFromSpawn(byName)
        if guild then
            rememberGuild(name or rawName, guild)
            return guild
        end
    end

    local okDisplay, displayName = pcall(function() return spawn.DisplayName() end)
    if okDisplay and displayName and displayName ~= rawName then
        local byDisplay = mq.TLO.Spawn('pc ' .. displayName)
        guild = guildFromSpawn(byDisplay)
        if guild then
            rememberGuild(name or rawName, guild)
            return guild
        end
    end

    if cacheKey then
        local cached = guildCache[cacheKey]
        if cached and not isUnknownGuild(cached) then
            return cached
        end
    end

    -- MQ's `guild` spawn search matches by guild ID internally, so it can
    -- identify members of your own guild even when Guild() returns Unknown Guild.
    local okMyGuild, myGuild = pcall(function() return mq.TLO.Me.Guild() end)
    if okMyGuild and not isUnknownGuild(myGuild) and rawName then
        local guildMate = mq.TLO.Spawn('pc =' .. rawName .. ' guild')
        if guildMate and guildMate() then
            rememberGuild(name or rawName, myGuild)
            return myGuild
        end
    end

    if cacheKey then
        local missCount = 0
        for key, time in pairs(guildMissCache) do
            missCount = missCount + 1
            if (mq.gettime() - time) > GUILD_MISS_RETRY_MS * 5 then
                guildMissCache[key] = nil
            end
        end
        if missCount > 128 then guildMissCache = {} end
        guildMissCache[cacheKey] = mq.gettime()
    end

    return nil
end

local useInvis = true
local function new(myAch)
    local helpers = {}
    helpers.pathCache = {}
    helpers.lastCacheClear = os.clock()
    helpers.spawnMatchCache = {}

    -- Print format function
    function helpers.printf(...)
        BL.info(string.format(...))
    end

    function helpers.setUseInvis(value)
        useInvis = value
    end

    function helpers.isMouseButtonDown(button)
        -- 0 = left, 1 = right, 2 = middle
        return ImGui.IsMouseDown(button)
    end

    -- Check if a spawn is within a certain Z-axis distance from the reference point
    -- @param spawnOrID number|spawn - Spawn ID or an already-resolved spawn TLO
    -- @param maxZDistance number - Maximum allowed Z-axis distance
    -- @param minZDistance number - Minimum allowed Z-axis distance (optional, defaults to 0)
    -- @param refZ number - Reference Z coordinate (optional, uses current player Z if not provided)
    -- @return boolean - True if within Z distance range, false otherwise
    -- @return number - The actual Z distance (spawnZ - refZ)
    function helpers.checkZDistance(spawnOrID, maxZDistance, minZDistance, refZ)
        minZDistance = minZDistance or 0 -- Default to 0 for backward compatibility
        refZ = refZ or (mq.TLO.Me.Z() or 0) -- Use provided refZ or current position

        local spawn = type(spawnOrID) == 'number' and mq.TLO.Spawn(spawnOrID) or spawnOrID
        if not spawn or not spawn() or not spawn.ID() or spawn.ID() == 0 then
            return false, 0
        end

        local spawnZ = spawn.Z() or 0
        local zDiff = spawnZ - refZ -- Directional difference (positive = above, negative = below)

        -- Check if spawn is within Z range
        local inRange = zDiff >= minZDistance and zDiff <= maxZDistance
        return inRange, zDiff
    end

    -- Calculate 2D distance from a reference point to a spawn (for map comparison)
    -- @param spawnOrID number|spawn - Spawn ID or an already-resolved spawn TLO
    -- @param refX number - Reference X coordinate
    -- @param refY number - Reference Y coordinate
    -- @return number - The 2D distance from reference point to spawn
    function helpers.distanceFromReference2D(spawnOrID, refX, refY)
        local spawn = type(spawnOrID) == 'number' and mq.TLO.Spawn(spawnOrID) or spawnOrID
        if not spawn or not spawn() or not spawn.ID() or spawn.ID() == 0 then
            return math.huge
        end

        local spawnX = spawn.X() or 0
        local spawnY = spawn.Y() or 0

        -- Calculate 2D distance (X/Y only, like the map circle)
        local xDiff = spawnX - refX
        local yDiff = spawnY - refY

        return math.sqrt(xDiff * xDiff + yDiff * yDiff)
    end

    -- Calculate distance from a reference point to a spawn
    -- @param spawnID number - The ID of the spawn to check
    -- @param refX number - Reference X coordinate
    -- @param refY number - Reference Y coordinate
    -- @param refZ number - Reference Z coordinate (optional, uses current player Z if not provided)
    -- @return number - The 3D distance from reference point to spawn
    function helpers.distanceFromReference(spawnID, refX, refY, refZ)
        local spawn = mq.TLO.Spawn(spawnID)
        if not spawn or not spawn.ID() or spawn.ID() == 0 then
            return math.huge
        end

        local spawnX = spawn.X() or 0
        local spawnY = spawn.Y() or 0
        local spawnZ = spawn.Z() or 0

        -- Use provided refZ or current player Z as fallback
        refZ = refZ or (mq.TLO.Me.Z() or 0)

        -- Calculate 3D distance from reference point
        local xDiff = spawnX - refX
        local yDiff = spawnY - refY
        local zDiff = spawnZ - refZ

        return math.sqrt(xDiff * xDiff + yDiff * yDiff + zDiff * zDiff)
    end

    -- Reference circle functions for distance visualization
    function helpers.showReferenceCircle(referenceX, referenceY, referenceZ, pullRadius)
        if referenceX ~= 0 or referenceY ~= 0 then
            -- More aggressive cleanup - remove all possible circles first
            mq.cmd('/squelch /maploc remove hunter_ref')
            mq.cmd('/squelch /maploc remove') -- Remove all maploc markers as fallback

            -- Small delay to ensure removal completes
            if not ImGui then
                mq.delay(100)
            end

            -- Create new circle at reference point with red color
            -- Minimize the X by setting smallest size/width and black color to blend with background
            local redR, redG, redB = 220, 20, 60 -- Crimson red
            mq.cmdf('/squelch /maploc %d %d %d size 10 width 1 color 0 0 0 radius %d rcolor %d %d %d label "Range: %d" hunter_ref',
                    referenceY, referenceX, referenceZ, pullRadius, redR, redG, redB, pullRadius)
        end
    end

    function helpers.hideReferenceCircle()
        -- Try specific removal first
        mq.cmd('/squelch /maploc remove hunter_ref')
        -- Fallback: remove all maploc markers (more aggressive)
        mq.cmd('/squelch /maploc remove')
    end

    ------- Sound System
    local ffi = require("ffi")

    -- C code definitions for Windows sound API
    ffi.cdef [[
    int sndPlaySoundA(const char *pszSound, unsigned int fdwSound);
    uint32_t waveOutSetVolume(void* hwo, uint32_t dwVolume);
    uint32_t waveOutGetVolume(void* hwo, uint32_t* pdwVolume);
    ]]

    local winmm = ffi.load("winmm")

    local SND_ASYNC = 0x0001
    local SND_LOOP = 0x0008
    local SND_FILENAME = 0x00020000
    local flags = SND_FILENAME + SND_ASYNC

    -- Function to play sound using Windows API
    function helpers.playSound(name)
        -- Try full path from MacroQuest directory
        local filename = mq.TLO.MacroQuest.Path() .. "\\lua\\hunterhood\\" .. name
        local result = winmm.sndPlaySoundA(filename, flags)
        if result == 0 then
            -- Try fallback path
            local fallback = "lua\\hunterhood\\" .. name
            result = winmm.sndPlaySoundA(fallback, flags)
        end
    end

    -- Find spawn by name with case-insensitive matching
    function helpers.findSpawn(spawn, nameMap)
    if not spawn then return 0 end

    -- Skip the target clear and delay in coroutines to avoid interference
    -- Only do this when not in ImGui context (main thread)
    if not ImGui and not coroutine.running() then
        mq.cmd("/target clear")
        mq.delay(100) -- Small delay to allow spawn list to update
    end

    local originalName = spawn
    if nameMap and nameMap[spawn] then
        spawn = nameMap[spawn]
    end

    -- Try exact match with npc =name syntax first
    local spawnObj = mq.TLO.Spawn('npc =' .. spawn)
    if spawnObj and spawnObj.ID() and spawnObj.ID() > 0 then
        -- Double-check the name matches exactly (case-insensitive)
        local cleanName = spawnObj.CleanName()
        if cleanName and cleanName:lower() == spawn:lower() then
            return spawnObj.ID()
        end
    end

    -- If no match, try with quotes for names with spaces
    spawnObj = mq.TLO.Spawn('npc ="' .. spawn .. '"')
    if spawnObj and spawnObj.ID() and spawnObj.ID() > 0 then
        local cleanName = spawnObj.CleanName()
        if cleanName and cleanName:lower() == spawn:lower() then
            return spawnObj.ID()
        end
    end

    -- If still no match, try without the = but with quotes
    spawnObj = mq.TLO.Spawn('npc "' .. spawn .. '"')
    if spawnObj and spawnObj.ID() and spawnObj.ID() > 0 then
        local cleanName = spawnObj.CleanName()
        if cleanName and cleanName:lower() == spawn:lower() then
            return spawnObj.ID()
        end
    end

    -- Last resort, try without quotes or = but verify the name matches exactly
    spawnObj = mq.TLO.Spawn('npc ' .. spawn)
    if spawnObj and spawnObj.ID() and spawnObj.ID() > 0 then
        local cleanName = spawnObj.CleanName()
        if cleanName and cleanName:lower() == spawn:lower() then
            return spawnObj.ID()
        end
    end

    return 0
end

    -- Case-insensitive substring match used only by user-added custom entries.
    -- Normal achievement entries keep using the exact findSpawn() matching.
    function helpers.spawnNameMatches(name, pattern)
        if type(name) ~= 'string' or type(pattern) ~= 'string' then return false end
        local trimmed = pattern:match('^%s*(.-)%s*$')
        if trimmed == '' then return false end
        return name:lower():find(trimmed:lower(), 1, true) ~= nil
    end

    -- Return every live NPC whose clean name contains `pattern` (case-insensitive).
    -- Results are cached briefly because navigation asks for them every tick.
    function helpers.findMatchingSpawns(pattern, zoneID)
        if type(pattern) ~= 'string' then return {} end
        local trimmed = pattern:match('^%s*(.-)%s*$')
        if trimmed == '' then return {} end

        -- Spawn data is only available for the zone we are actually in.
        -- Returning no matches for a different selected zone is safer than
        -- showing current-zone NPCs as if they belonged to that zone.
        local currentZoneID = mq.TLO.Zone.ID()
        if zoneID and tostring(zoneID) ~= tostring(currentZoneID) then
            return {}
        end
        zoneID = currentZoneID
        local needle = trimmed:lower()
        local now = mq.gettime and mq.gettime() or (os.clock() * 1000)
        local cache = helpers.spawnMatchCache
        if not cache then
            cache = {}
            helpers.spawnMatchCache = cache
        end

        -- Matched spawns are re-validated (alive/ID/distance) by callers, so a
        -- slightly longer TTL is safe and reduces repeated full-zone scans when
        -- many custom patterns are checked.
        local MATCH_CACHE_TTL = 250 -- ms
        local key = tostring(zoneID) .. '\1' .. needle
        local cached = cache[key]
        if cached and (now - cached.time) < MATCH_CACHE_TTL then
            return cached.spawns
        end

        local matches = {}
        local spawns = mq.getFilteredSpawns(function(spawn)
            if spawn.Type() ~= 'NPC' then
                return false
            end
            local name = spawn.CleanName()
            if not name or name == '' then return false end
            return name:lower():find(needle, 1, true) ~= nil
        end)

        for _, spawn in ipairs(spawns or {}) do
            if spawn() and spawn.Type() == 'NPC' and not spawn.Dead() then
                local id = spawn.ID()
                if id and id > 0 then
                    table.insert(matches, spawn)
                end
            end
        end

        cache[key] = { time = now, spawns = matches }

        -- Keep the cache from growing without bound.
        local count = 0
        for k, entry in pairs(cache) do
            count = count + 1
            if (now - entry.time) > 4000 then
                cache[k] = nil
            end
        end
        if count > 256 then
            helpers.spawnMatchCache = {}
        end

        return matches
    end

    -- Nearest live NPC matching a custom substring pattern.
    -- @return spawn|nil, distance|number
    function helpers.findNearestMatchingSpawn(pattern, zoneID)
        local matches = helpers.findMatchingSpawns(pattern, zoneID)
        local nearestSpawn, nearestDistance = nil, math.huge
        for _, spawn in ipairs(matches) do
            if spawn() and not spawn.Dead() then
                local distance = spawn.Distance3D() or math.huge
                if distance < nearestDistance then
                    nearestDistance = distance
                    nearestSpawn = spawn
                end
            end
        end
        return nearestSpawn, nearestDistance
    end

    -- Target named mob or nearest PH (for right-click functionality)
    -- @param mobName string - Name of named mob to target
    -- @param zoneID number - Zone ID to search in (current zone if nil)
    -- @param nameMap table - Name mapping table for spawn name corrections
    -- @return boolean - True if successfully targeted something, false otherwise
    function helpers.targetMobOrPH(mobName, zoneID, nameMap)
        if not mobName then return false end

        zoneID = zoneID or mq.TLO.Zone.ID()
        local spawnID = helpers.findSpawn(mobName, nameMap)

        if spawnID > 0 then
            -- Named mob is up, target it
            mq.cmd('/target id ' .. spawnID)
            printf('\a#f8bd21Targeted named mob: %s (ID: %d)', mobName, spawnID)
            return true
        else
            -- Named not up, try to target nearest PH
            local phList = require('Hunterhood.ph_list')
            local phs = phList.getPlaceholders(mobName, zoneID)

            if phs and #phs > 0 then
                local nearestPH = nil
                local nearestDist = 999999

                for _, ph in ipairs(phs) do
                    local phID = helpers.findSpawn(ph, nameMap)
                    if phID > 0 then
                        local phSpawn = mq.TLO.Spawn(phID)
                        if phSpawn() and not phSpawn.Dead() then
                            local dist = phSpawn.Distance()
                            if dist < nearestDist then
                                nearestDist = dist
                                nearestPH = phID
                            end
                        end
                    end
                end

                if nearestPH then
                    local phName = mq.TLO.Spawn(nearestPH).CleanName()
                    mq.cmd('/target id ' .. nearestPH)
                    printf('\a#f8bd21Targeted nearest PH for %s: %s (ID: %d)', mobName, phName, nearestPH)
                    return true
                else
                    printf('\arNo PHs found for %s', mobName)
                end
            else
                printf('\arNo PHs defined for %s', mobName)
            end
        end

        return false
    end

    -- Normalize mob names for comparison
    function helpers.normalizeName(name)
        if not name then return "" end
        return name:lower():gsub(" ", "_")
    end

    -- Check for any mobs on extended target (including PHs and named)
    function helpers.hasNonPHTargets(phList, hoodAch, currentZoneID, nameMap)
        -- Get current zone if not provided
        if not currentZoneID then
            currentZoneID = mq.TLO.Zone.ID()
        end

        -- Only check XTargets, ignore current target
        local xtargetCount = mq.TLO.Me.XTarget() or 0
        local closestAdd = nil
        local closestDistance = math.huge

        for i = 1, xtargetCount do
        local target = mq.TLO.Me.XTarget(i)
        if target() and target.ID() > 0 then
            local spawn = mq.TLO.Spawn(target.ID())
            if spawn() and not spawn.Dead() then
                -- Skip PC targets
                if spawn.Type() == "PC" then
                    goto continue
                end

                local spawnName = spawn.CleanName()
                local spawnDistance = spawn.Distance3D() or math.huge

                -- Check if this is a named mob (using nameMap if available).
                -- Custom entries are substring patterns, so any matching live
                -- NPC counts as a named target for add handling.
                local isNamed = false
                for _, mob in ipairs(hoodAch.Spawns) do
                    local mobName = nameMap and nameMap[mob.name] or mob.name
                    if mob.isCustom then
                        if helpers.spawnNameMatches(spawnName, mobName) then
                            isNamed = true
                            break
                        end
                    elseif mobName == spawnName then
                        isNamed = true
                        break
                    end
                end

                    if spawnDistance > 400 and not isNamed then
                        helpers.printf("\aySkipping add %s - too far away (%.1f)", spawnName, spawnDistance)
                        goto continue
                    end

                    -- Track the closest mob on extended target
                    if spawnDistance < closestDistance then
                        closestDistance = spawnDistance
                        closestAdd = spawn
                        --helpers.printf("\arEngaging target: %s (%.1f away)", spawnName, spawnDistance)
                    end
                end
            end
            ::continue::
        end

        return closestAdd ~= nil, closestAdd
    end

    -- Get achievement ID for a zone
    function helpers.getHoodAchID(zoneID, zoneMap)
        if zoneID and zoneMap[zoneID] then
            return zoneMap[zoneID]
        end
        return 0
    end

    -- Get current zone's achievement ID
    function helpers.getCurrentZoneAchID(zoneMap)
        local zoneID = mq.TLO.Zone.ID()
        local zoneName = mq.TLO.Zone.Name() or ""
        --printf('Debug: Current zone ID: %d, Zone name: %s', zoneID, zoneName)

        -- First try direct zone ID mapping
        if zoneMap[zoneID] then
            --printf('Debug: Found achievement ID %d for zone %d', zoneMap[zoneID], zoneID)
            return zoneMap[zoneID]
        end

        -- If no direct mapping, try to find achievement by zone name
        --printf('Debug: No direct mapping for zone %d, trying name-based lookup', zoneID)

        -- Try different achievement name patterns
        local patterns = {
            "Hunter of the " .. zoneName,
            "Hunter of " .. zoneName,
            zoneName .. " Hunter"
        }

        -- Check each pattern
        for _, pattern in ipairs(patterns) do
            local ach = mq.TLO.Achievement(pattern)
            if ach and ach() and ach.ID() > 0 then
                printf('Debug: Found achievement by name "%s": ID %d', pattern, ach.ID())
                return ach.ID()
            end
        end

        printf('Debug: No achievement found for zone %d (%s)', zoneID, zoneName)
        return 0
    end

    -- Calculate percentage of completed objectives
    function helpers.getPctCompleted(achID, myHunterSpawn, curHunterAch)
        local tmp = 0
        local ach = myAch(achID)
        for _, hunterSpawn in ipairs(myHunterSpawn) do
            if ach and ach.Objective(hunterSpawn) and ach.Objective(hunterSpawn).Completed() then
                tmp = tmp + 1
            end
        end
        local totalDone = string.format('%d/%d', tmp, curHunterAch.Count)
        if tmp == curHunterAch.Count then
            totalDone = 'Completed!'
        end
        return tmp / curHunterAch.Count, totalDone
    end

    -- Check group member status in zone and distance
    -- Returns: isAllInRange, statusTable
    -- statusTable is a list of {name, status} where status is either:
    --   - true if in zone and within maxDistance
    --   - false if not in zone
    --   - number (distance) if in zone but beyond maxDistance
    function helpers.getGroupMemberStatus(maxDistance)
        maxDistance = maxDistance or 200 -- Default to 200 units if not specified
        local status = {}
        local allInRange = true

        -- If not in a group, return true with empty status
        if not mq.TLO.Group() or mq.TLO.Group.Members() == 0 then
            return true, {}
        end

        -- Check each group member (note: Group.Members() does not include yourself)
        for i = 1, mq.TLO.Group.Members() do
            local member = mq.TLO.Group.Member(i)
            if member() then
                local name = member.CleanName()

                -- Skip if we can't get the member's name (they're not loaded)
                if not name or name == "" then
                    goto continue
                end

                local spawn = mq.TLO.Spawn(string.format('pc =%s', name))

                if not spawn() or spawn.ID() == 0 then
                    -- Member is not in zone - only fail if they're actually online
                    if member.Level() and member.Level() > 0 then
                        table.insert(status, { name = name, status = false })
                        -- Don't set allInRange to false for out of zone members
                        -- They might be on another task or waiting at zone line
                    end
                else
                    -- Member is in zone, check distance
                    local distance = spawn.Distance3D() or 0
                    if distance > maxDistance then
                        table.insert(status, { name = name, status = distance })
                        allInRange = false
                    else
                        table.insert(status, { name = name, status = true })
                    end
                end
            end
            ::continue::
        end

        return allInRange, status
    end

    -- Get the current zone's data
    function helpers.getCurrentZoneData(zoneMap, zone_lists)
        local currentZoneID = mq.TLO.Zone.ID()
        local currentZoneName = mq.TLO.Zone.Name()

        if not currentZoneID or currentZoneID == 0 then return nil, nil end

        -- First check zoneMap for exact match
        if zoneMap[currentZoneID] then
            for exp, zones in pairs(zone_lists) do
                for _, zone in ipairs(zones) do
                    if zone.id == currentZoneID then
                        return exp, zone
                    end
                end
            end
        end

        -- If no exact match, check zone names (case-insensitive)
        if currentZoneName then
            currentZoneName = currentZoneName:lower()
            for exp, zones in pairs(zone_lists) do
                for _, zone in ipairs(zones) do
                    local zoneName = zone.name()
                    if zoneName and zoneName:lower():find(currentZoneName, 1, true) then
                        return exp, zone
                    end
                end
            end
        end

        return nil, nil
    end

    -- Short-lived cache for path checks. Navigation.PathLength is by far the
    -- most expensive per-candidate check in target selection, and the same
    -- spawns get re-evaluated on consecutive frames while looking for a mob.
    -- Kept separate from helpers.pathCache (used by findNearestSpawnWithPathing).
    local NAV_PATH_CACHE_TTL = 2 -- seconds
    local navPathCache = {}
    local navPathCacheZone = nil
    local navPathCacheSize = 0

    -- Simple path validation using PathLength
    -- @param spawn table - The spawn to check
    -- @return boolean - True if spawn has valid path, false otherwise
    function helpers.hasValidPath(spawn)
        if not spawn or not spawn() then
            return false
        end

        local id = spawn.ID()
        if not id or id <= 0 then return false end

        -- Spawn IDs can be reused across zones, so drop the cache on zone change.
        local zoneID = mq.TLO.Zone.ID()
        if zoneID ~= navPathCacheZone then
            navPathCache = {}
            navPathCacheZone = zoneID
            navPathCacheSize = 0
        end

        local now = os.clock()
        local cached = navPathCache[id]
        if cached and (now - cached.time) < NAV_PATH_CACHE_TTL then
            return cached.valid
        end

        local pathLength = mq.TLO.Navigation.PathLength("id " .. id)()
        local hasPath = (pathLength and pathLength > 0) or false
        navPathCache[id] = { time = now, valid = hasPath }
        navPathCacheSize = navPathCacheSize + 1

        if navPathCacheSize > 512 then
            for k, entry in pairs(navPathCache) do
                if (now - entry.time) >= NAV_PATH_CACHE_TTL then
                    navPathCache[k] = nil
                    navPathCacheSize = navPathCacheSize - 1
                end
            end
            if navPathCacheSize > 512 then
                navPathCache = {}
                navPathCacheSize = 0
            end
        end

        return hasPath
    end

    -- Check if player is facing the target within 20 degrees
    ---@return boolean - True if facing target, false otherwise
    function helpers.FacingTarget()
        if mq.TLO.Target.ID() == 0 then return true end
        return math.abs(mq.TLO.Target.HeadingTo.DegreesCCW() - mq.TLO.Me.Heading.DegreesCCW()) <= 20
    end

    function helpers.findNearestSpawnWithPathing(spawns, maxCandidates)
        local now = os.clock()
        local pathCache = helpers.pathCache or {}
        local lastCacheClear = helpers.lastCacheClear or 0
        local CACHE_DURATION = 5 -- seconds

        -- Clear cache every CACHE_DURATION seconds
        if now - lastCacheClear > CACHE_DURATION then
            pathCache = {}
            lastCacheClear = now
            helpers.pathCache = pathCache
            helpers.lastCacheClear = lastCacheClear
        end

        -- First pass: find closest candidates by direct distance
        local candidates = {}
        for _, spawn in ipairs(spawns) do
            if spawn and spawn() and not spawn.Dead() then
                local dist = spawn.Distance3D() or math.huge
                table.insert(candidates, {
                    spawn = spawn,
                    dist = dist,
                    id = spawn.ID()
                })
            end
        end

        -- Sort by direct distance
        table.sort(candidates, function(a, b) return a.dist < b.dist end)

        -- Only check the closest N candidates with pathfinding
        local bestSpawn = nil
        local minPathDist = math.huge
        local checked = 0

        for _, candidate in ipairs(candidates) do
            if checked >= (maxCandidates or 5) then break end

            -- Check cache first
            local pathLength = pathCache[candidate.id]

            if not pathLength then
                -- Not in cache, calculate path
                pathLength = mq.TLO.Navigation.PathLength(candidate.id)()
                pathCache[candidate.id] = pathLength
                helpers.pathCache = pathCache
                coroutine.yield() -- Prevent freezing
            end

            -- Only consider valid paths
            if pathLength > 0 and pathLength < minPathDist then
                minPathDist = pathLength
                bestSpawn = candidate.spawn
            end

            checked = checked + 1
        end

        -- If no valid paths found, fall back to direct distance
        return bestSpawn or (candidates[1] and candidates[1].spawn)
    end

    -- Get group member class information and invisibility priority
    -- @return table - List of group members with their classes and invis capabilities
    function helpers.getGroupInvisInfo()
        local groupInfo = {}
        local groupSize = mq.TLO.Group.GroupSize() or 0

        -- Add script runner first
        local myClass = mq.TLO.Me.Class() or ""
        table.insert(groupInfo, {
            name = mq.TLO.Me.CleanName() or "You",
            class = myClass,
            level = mq.TLO.Me.Level() or 0,
            isMerc = false,
            isRunner = true
        })

        -- Add other group members
        if groupSize > 1 then
            for i = 1, groupSize - 1 do
                local member = mq.TLO.Group.Member(i)
                if member() then
                    local spawn = member.Spawn
                    if spawn() then
                        table.insert(groupInfo, {
                            name = spawn.CleanName() or "Unknown",
                            class = member.Class() or "",
                            level = member.Level() or 0,
                            isMerc = member.Mercenary() or false,
                            isRunner = false
                        })
                    end
                end
            end
        end

        return groupInfo
    end

    -- Determine best invisibility method based on group composition
    -- @return table - Invis method info with priority and command
    function helpers.getBestInvisMethod()
        local groupInfo = helpers.getGroupInvisInfo()
        local availableMethods = {}

        -- Define invisibility methods with their priorities (lower number = higher priority)
        local invisMethods = {
            {
                name = "Bard AA",
                priority = 1,
                classes = {"Bard"},
                commands = {"/alt act 231", "/squelch /noparse /docommand /dgza /alt act 231"}, -- Shauri's Sonorous Clouding
                aaRequired = false,
                levelRequired = 110
            },
            {
                name = "Shaman AA",
                priority = 2,
                classes = {"Shaman"},
                commands = {"/dgza /alt act 630"}, -- Group Silent Presence
                aaRequired = true,
                levelRequired = 100
            },
            {
                name = "Druid AA",
                priority = 2,
                classes = {"Druid"},
                commands = {"/dgza /alt act 518"}, -- Shared Camo
                aaRequired = true,
                levelRequired = 85
            },
            {
                name = "Enchanter AA",
                priority = 3,
                classes = {"Enchanter"},
                commands = {"/dgza /alt act 1210"}, -- Group Perfected Invisibility
                aaRequired = true,
                levelRequired = 76
            },
            {
                name = "Mage AA",
                priority = 3,
                classes = {"Magician"},
                commands = {"/dgza /alt act 1210"}, -- Group Perfected Invisibility
                aaRequired = true,
                levelRequired = 76
            },
            {
                name = "Ranger AA",
                priority = 3,
                classes = {"Ranger"},
                commands = {"/dgza /alt act 518"}, -- Shared Camo
                aaRequired = true,
                levelRequired = 85
            },
        }

        -- Check which methods are available based on group composition
        for _, member in ipairs(groupInfo) do
            if not member.isMerc then -- Skip mercenaries
                for _, method in ipairs(invisMethods) do
                    -- Check if member's class can use this method
                    for _, class in ipairs(method.classes) do
                        if member.class:lower():find(class:lower(), 1, true) then
                            -- Check level requirement
                            if member.level >= method.levelRequired then
                                -- For AA abilities, we could add additional checks here
                                -- For now, assume they have the AA if they meet level requirement

                                table.insert(availableMethods, {
                                    member = member,
                                    method = method
                                })
                            end
                        end
                    end
                end
            end
        end

        -- Sort by priority (lower number = higher priority)
        table.sort(availableMethods, function(a, b)
            return a.method.priority < b.method.priority
        end)

        -- Return the best available method
        if #availableMethods > 0 then
            local best = availableMethods[1]
            return {
                member = best.member,
                method = best.method,
                commands = best.method.commands,
                description = string.format("%s (%s - %s)",
                    best.method.name,
                    best.member.name,
                    best.member.class)
            }
        end

        return nil -- No invisibility method available
    end

    -- Cast invisibility using the best available method
    -- @return boolean - True if invisibility was cast, false otherwise
    function helpers.castGroupInvisibility()
        local invisMethod = helpers.getBestInvisMethod()

        if not invisMethod then
            printf("\arNo group invisibility method available")
            return false
        end

        printf("\ayCasting invisibility: %s", invisMethod.description)

        -- Execute all commands for this method
        for _, command in ipairs(invisMethod.commands) do
            mq.cmd("/squelch " .. command)
        end

        return true
    end

    -- Debug function to show available invisibility methods
    function helpers.debugInvisMethods()
        local groupInfo = helpers.getGroupInvisInfo()
        local invisMethod = helpers.getBestInvisMethod()

        printf("\a#f8bd21=== Invisibility Debug Info ===")
        printf("\ayGroup Members:")
        for _, member in ipairs(groupInfo) do
            local mercTag = member.isMerc and " (Merc)" or ""
            local runnerTag = member.isRunner and " (You)" or ""
            printf("  - %s%s: Level %d %s%s",
                member.name, mercTag, member.level, member.class, runnerTag)
        end

        if invisMethod then
            printf("\a#f8bd21Best Available Method: %s", invisMethod.description)
        else
            printf("\arNo invisibility methods available in group")
        end

        printf("\a#f8bd21=== End Debug Info ===")
    end

    -- True if you or any non-merc group member is currently invisible
    function helpers.anyoneInvisible()
        if mq.TLO.Me.Invis() then return true end
        local groupSize = mq.TLO.Group.GroupSize() or 0
        for i = 1, groupSize - 1 do
            local member = mq.TLO.Group.Member(i)
            if member() and not member.Mercenary() then
                local spawn = member.Spawn
                if spawn() and spawn.Invis() then
                    return true
                end
            end
        end
        return false
    end

    -- Called when an add is detected: drop invis on the whole group, but only
    -- if someone is actually still invisible.
    -- @return boolean - True if /makemevisible was sent
    function helpers.breakInvisForAdd()
        if not helpers.anyoneInvisible() then return false end
        printf("\ayAdd detected - dropping invisibility")
        mq.cmd("/squelch /docommand /dgza /makemevisible")
        mq.cmd("/squelch /makemevisible")
        return true
    end


    -- While in combat, periodically check whether anyone picked up invisibility.
    -- This is independent of navigation state, so it also works when navigation
    -- is stopped or inactive.
    local lastCombatInvisCheck = 0
    function helpers.breakInvisInCombat()
        local now = os.clock()
        if (now - lastCombatInvisCheck) < 1 then
            return false
        end
        lastCombatInvisCheck = now

        if not mq.TLO.Me.Combat() or not helpers.anyoneInvisible() then
            return false
        end

        printf("\ayInvisible group member detected during combat - dropping invisibility")
        mq.cmd("/squelch /docommand /dgza /makemevisible")
        mq.cmd("/squelch /makemevisible")
        return true
    end

    -- Check if group needs invisibility
    function helpers.groupNeedsInvis()
        -- First check if invis is disabled
        if not useInvis then
            return false
        end

        -- Check for any NPC targets on extended target (ignore PCs)
        local xtargetCount = mq.TLO.Me.XTarget() or 0
        local hasNPCOnXTarget = false
        if xtargetCount > 0 then
            for i = 1, xtargetCount do
                local xtarget = mq.TLO.Me.XTarget(i)
                if xtarget() and xtarget.ID() > 0 then
                    local spawn = mq.TLO.Spawn(xtarget.ID())
                    if spawn() and not spawn.Dead() and spawn.Type() ~= "PC" then
                        hasNPCOnXTarget = true
                        break
                    end
                end
            end
        end
        if hasNPCOnXTarget then
            --printf("\\arCannot check invis - mobs on extended target!")
            return false
        end

        local groupSize = mq.TLO.Group.GroupSize() or 0

        local membersNeedingInvis = 0
        local totalMembersChecked = 0

        -- First check the script runner
        local myInvis = mq.TLO.Me.Invis()

        if myInvis ~= nil then
            totalMembersChecked = totalMembersChecked + 1
            if myInvis == false then
                --printf("\\ayDEBUG: I am not invisible")
                membersNeedingInvis = membersNeedingInvis + 1
            end
        else
            printf("\\ayDEBUG: Can't see my own invis status")
        end

        -- Then check other group members if in a group
        if groupSize > 1 then
            for i = 1, groupSize - 1 do
                local member = mq.TLO.Group.Member(i)
                if member() then
                    local spawn = member.Spawn
                    if spawn() and not member.Mercenary() then
                        local memberInvis = spawn.Invis()

                        if memberInvis ~= nil then
                            totalMembersChecked = totalMembersChecked + 1
                            if memberInvis == false then
                                --printf("\\ayDEBUG: %s is not invisible", spawn.CleanName() or "Unknown")
                                membersNeedingInvis = membersNeedingInvis + 1
                            end
                        end
                    end
                end
            end
        end

        return membersNeedingInvis > 0
    end

    -- List non-guild players within range as {name, guild} entries. Used by
    -- both panic detection and the PC count tooltip so they always agree.
    function helpers.getNonGuildInRange(maxRange)
        maxRange = maxRange or 200 -- Default 200 range

        -- Get your guild name
        local my_guild = mq.TLO.Me.Guild()
        local in_guild = not isUnknownGuild(my_guild)

        -- Get all PC spawns
        local spawn_filter = function(spawn)
            return spawn.Type() == "PC" and spawn.ID() ~= mq.TLO.Me.ID() and (spawn.Distance3D() or 999) <= maxRange
        end

        local pc_spawns = mq.getFilteredSpawns(spawn_filter)
        local entries = {}

        for _, spawn_obj in ipairs(pc_spawns) do
            if spawn_obj and spawn_obj.Name and spawn_obj.Name() then
                local okName, cleanName = pcall(function() return spawn_obj.CleanName() or spawn_obj.Name() end)
                local name = okName and cleanName or spawn_obj.Name()
                local guild = resolveGuild(spawn_obj)

                -- If not in your guild (or no guild), include it
                if (in_guild and guild ~= my_guild) or not in_guild then
                    entries[#entries + 1] = {
                        name = name,
                        guild = guild or "No Guild",
                    }
                end
            end
        end

        return entries
    end

    -- Function to check for non-guild members within range (for panic detection)
    function helpers.checkNonGuildInRange(maxRange)
        return #helpers.getNonGuildInRange(maxRange)
    end

    -- Check if all group members are in the same zone
    -- Uses distance as proxy since member.Zone TLO access has issues
    function helpers.areAllGroupMembersInZone()
        local groupSize = mq.TLO.Group.GroupSize() or 0
        if groupSize <= 1 then
            return true -- Only you, so trivially all in zone
        end

        for i = 1, groupSize - 1 do
            local member = mq.TLO.Group.Member(i)
            if member() then
                local spawn = member.Spawn
                if spawn() then
                    local distance = spawn.Distance3D() or 0
                    -- If distance is >= 999999, member is likely in different zone
                    if distance >= 999999 then
                        return false
                    end
                end
            end
        end

        return true
    end

    -- Get list of group members not in the same zone
    -- Uses distance as proxy since member.Zone TLO access has issues
    function helpers.getGroupMembersNotInZone()
        local notInZone = {}
        local groupSize = mq.TLO.Group.GroupSize() or 0
        if groupSize <= 1 then
            return notInZone -- Only you, so no one to check
        end

        for i = 1, groupSize - 1 do
            local member = mq.TLO.Group.Member(i)
            if member() then
                local spawn = member.Spawn
                if spawn() then
                    local distance = spawn.Distance3D() or 0
                    -- If distance is >= 999999, member is likely in different zone
                    if distance >= 999999 then
                        table.insert(notInZone, spawn.CleanName() or "Unknown")
                    end
                end
            end
        end

        return notInZone
    end

    return helpers
end

return {
    new = new,
    areAllGroupMembersInZone = function()
        return new().areAllGroupMembersInZone()
    end,
    getGroupMembersNotInZone = function()
        return new().getGroupMembersNotInZone()
    end,
    checkNonGuildInRange = function(maxRange)
        return new().checkNonGuildInRange(maxRange)
    end,
    getNonGuildInRange = function(maxRange)
        return new().getNonGuildInRange(maxRange)
    end,
    resolveGuild = resolveGuild
}
