--[[
    GuilePuzzle.lua -- Guile weapon-rack puzzle solver + chain runner

    Board tab:
        Set each rack exactly as it appears in game (top slot first); click a
        slot to cycle it Sword -> Axe -> Spear -> Empty.  Solve produces
        an optimal chain such as:

            R2Ax>R4, R1Sw>R2, R1Ax>R4, R3Ax>R4, R3Sp>R1, ...

    Runner tab:
        Parse/paste a chain and run it.  R# = rack number (1-4),
        Ax/Sw/Sp = weapon type (axe / sword / spear), > = move the weapon from
        the source rack into the destination rack.  For each step the script
        navigates to the source rack's switch, targets the door and clicks it
        (weapon lands on the cursor), then /autoinventory equips it in the
        primary slot.  It then repeats the nav/door/click on the destination
        rack to place it.  Rack -> switch ids: R1=336, R2=323, R3=297, R4=310.
        Switch 360 is the puzzle reset (restores the initial layout and clears a
        held weapon); use /guilepuzzle resetpuzzle or the Reset Puzzle button.
        Each pickup/place is tried up to 3 times.  If it still fails, the chain
        stops and leaves mq2boxr paused for intervention.

    Rack mechanics (verified against FoF Weapon Rack Solver's source and logs):
        * take the BOTTOM-MOST weapon from the source rack
        * place it directly BELOW the destination rack's bottom-most weapon
          (empty rack -> top slot; bottom slot occupied -> cannot place)
        * the moved weapon must match the destination's bottom-most weapon
        * goal: three full single-type racks + one empty rack

    Slash commands:
        /guilepuzzle                    open / close (or expand) this window
        /guilepuzzle solve              solve the board shown in the editor
        /guilepuzzle board              switch to the board editor
        /guilepuzzle clearboard         clear the board editor
        /guilepuzzle <chain>            parse the chain and show it
        /guilepuzzle paste              parse the clipboard
        /guilepuzzle paste run          parse the clipboard and start
        /guilepuzzle start | run        start the parsed chain
        /guilepuzzle pause | resume     pause / resume a running chain
        /guilepuzzle stop               stop a running chain
        /guilepuzzle clear              clear the input and parsed steps
        /guilepuzzle resetpuzzle        click reset switch 360, then be ready
                                        to run the chain again from step 1
        /guilepuzzle resetpuzzle run    click reset switch 360, then start
        /guilepuzzle end                stop the chain and unload the script
        /guilepuzzle reset              force the window visible, uncollapsed,
                                        and back at a known on-screen position

    The clipboard route is handy when using an external solver:
        /guilepuzzle paste run
]]

---@type Mq
local mq = require('mq')
---@type ImGui
local imgui = require('ImGui')
local BL = require("biggerlib")

local SCRIPT_NAME = 'GuilePuzzle'
BL.info("GuilePuzzle v1.21 loaded")

local Config = {
    rackCount   = 4,
    pickupDelay = 500,  -- ms to wait after /autoinventory
    placeDelay  = 500,  -- ms to wait after the destination click
    pollDelay   = 100,  -- ms between main-loop / pause checks
    logLimit    = 200,
    maxSolveStates = 300000, -- guard against a pathological board freezing the UI
    actionTimeout  = 10000,  -- ms to wait for stun/root to clear or inventory to settle
    targetTimeout  = 5000,   -- ms to wait for /doortarget to take effect
    retargetInterval = 500,  -- ms between re-issued /doortarget attempts
    navArriveDistance = 12,   -- distance to door (game units) that counts as "close enough"
    navStallMs      = 750,   -- ms of stillness near the door before treating nav as arrived
    navStuckMs      = 5000,  -- ms of stillness far from the door before giving up on this nav
    inventoryPoll  = 50,     -- ms between inventory state checks
    pickupSettle   = 800,    -- ms before re-clicking a rack whose click was dropped
    equipReissue   = 1000,   -- ms between /autoinventory re-issues while waiting for equip
    pickupAttempts = 3,      -- initial pickup + 2 retries before pausing
    placeAttempts  = 3,      -- initial place + 2 retries before pausing
    retryDelay     = 300,    -- ms between attempts
    resetDelay     = 1500,   -- ms after clicking reset switch 360 before running
}

local WEAPON_LABEL = {
    axe = 'Axe',
    sword = 'Sword',
    spear = 'Spear',
}

-- Exact in-game item names for each weapon type, used to verify pickups and
-- placements.
local WEAPON_NAME = {
    axe = 'Manor Axe',
    sword = 'Manor Sword',
    spear = 'Manor Spear',
}

-- In-game switch/door id for each rack, used by the pickup/place actions.
local RACK_SWITCH = {
    [1] = 336,
    [2] = 323,
    [3] = 297,
    [4] = 310,
}

-- Separate switch that resets the puzzle to its initial layout and clears any
-- weapon from the cursor/primary slot.  Clicked manually, never as a chain step.
local RESET_SWITCH = 360

-- Board slot codes: 0 empty, 1 sword, 2 spear, 3 axe (same order as the
-- reference solver so its rule masks map directly).
local SLOT_EMPTY, SLOT_SWORD, SLOT_SPEAR, SLOT_AXE = 0, 1, 2, 3
local SLOT_LABEL = {
    [SLOT_EMPTY] = 'Empty',
    [SLOT_SWORD] = 'Sword',
    [SLOT_SPEAR] = 'Spear',
    [SLOT_AXE]   = 'Axe',
}
local SLOT_ABBREV = {
    [SLOT_SWORD] = 'Sw',
    [SLOT_SPEAR] = 'Sp',
    [SLOT_AXE]   = 'Ax',
}
local SLOT_COLOR = {
    [SLOT_SWORD] = { 0.30, 0.55, 1.00 },
    [SLOT_SPEAR] = { 0.35, 0.85, 0.45 },
    [SLOT_AXE]   = { 1.00, 0.60, 0.25 },
}

-- R2Ax>R4 / r2ax>r4 / R1 Sw -> R2 / R2Ax=>R4 are all accepted.
local STEP_PATTERN = '[Rr]%s*(%d+)%s*([%a]+)%s*[-=]*>%s*[Rr]%s*(%d+)'

local State = {
    input = '',
    steps = {},
    parseErrors = {},
    running = false,
    paused = false,
    aborted = false,
    boxrPausedByUs = false,
    pendingStart = false,
    pendingReset = false,
    pendingResetRun = false,
    currentStep = 0,
    status = 'Idle',
    runStart = nil,   -- mq.gettime() when the chain started, nil when idle
    log = {},
    logDirty = false,
    showWindow = true,
    collapsed = false,
    forceExpand = true,  -- undo a collapsed window saved by ImGui
    resetPosition = false, -- move the window back on-screen
    board = {
        { 0, 0, 0, 0 },
        { 0, 0, 0, 0 },
        { 0, 0, 0, 0 },
        { 0, 0, 0, 0 },
    },
    tabRequest = nil,    -- 'board' | 'runner', consumed by DrawTabs
    solvedChain = '',
    solveInfo = '',
    solveError = '',
}

------------------------------------------------------------------
-- Helpers
------------------------------------------------------------------

local function Echo(fmt, ...)
    local msg = select('#', ...) > 0 and string.format(fmt, ...) or tostring(fmt)
    printf('\at[%s]\ax %s', SCRIPT_NAME, msg)
end

local function Log(fmt, ...)
    local msg = select('#', ...) > 0 and string.format(fmt, ...) or tostring(fmt)
    State.log[#State.log + 1] = ('%s  %s'):format(os.date('%H:%M:%S'), msg)
    while #State.log > Config.logLimit do
        table.remove(State.log, 1)
    end
    State.logDirty = true
end

local function ClipboardText()
    local ok, text = pcall(imgui.GetClipboardText)
    if ok and type(text) == 'string' then
        return text
    end
    return ''
end

-- Accepts Ax, Axe, A, Sw, Sword, S, Sp, Spear, P (case-insensitive).
local function NormalizeWeapon(code)
    local c = tostring(code or ''):lower()
    if c:sub(1, 2) == 'ax' or c == 'a' then
        return 'axe'
    elseif c:sub(1, 2) == 'sp' or c == 'p' then
        return 'spear'
    elseif c:sub(1, 2) == 'sw' or c == 's' then
        return 'sword'
    end
    return nil
end

------------------------------------------------------------------
-- Parser
------------------------------------------------------------------

---@param text string
---@return table[] steps
---@return string[] errors
local function ParseChain(text)
    local steps, errors = {}, {}
    text = tostring(text or '')

    local pos = 1
    while true do
        local first, last, src, code, dst = text:find(STEP_PATTERN, pos)
        if not first then
            break
        end

        local raw = text:sub(first, last)
        local srcNum = tonumber(src)
        local dstNum = tonumber(dst)
        local weapon = NormalizeWeapon(code)

        if not weapon then
            errors[#errors + 1] = ('Unknown weapon "%s" in "%s"'):format(code, raw)
        elseif not srcNum or srcNum < 1 or srcNum > Config.rackCount then
            errors[#errors + 1] = ('Source rack out of range in "%s"'):format(raw)
        elseif not dstNum or dstNum < 1 or dstNum > Config.rackCount then
            errors[#errors + 1] = ('Destination rack out of range in "%s"'):format(raw)
        else
            steps[#steps + 1] = {
                index = #steps + 1,
                src = srcNum,
                dst = dstNum,
                weapon = weapon,
                label = WEAPON_LABEL[weapon],
                raw = (raw:gsub('%s+', '')),
            }
        end

        pos = last + 1
    end

    -- Report chunks that look like they were meant to be a step but did not
    -- parse cleanly (for example "R2>R4" with no weapon type).
    for token in text:gmatch('[^,;%c]+') do
        token = token:match('^%s*(.-)%s*$') or ''
        if token ~= '' and token:find('[Rr]%s*%d') and not token:find(STEP_PATTERN) then
            errors[#errors + 1] = ('Could not parse "%s"'):format(token)
        end
    end

    return steps, errors
end

------------------------------------------------------------------
-- Board / solver
--
-- Exact rule set of the in-game racks (confirmed against all logged
-- boards from FoF Weapon Rack Solver):
--   * pick the bottom-most weapon in the source rack
--   * destination slot is the top slot when empty, otherwise the slot
--     immediately BELOW the destination's bottom-most weapon
--   * a non-empty destination only accepts the type of its bottom-most
--     weapon
--   * if the destination's bottom slot is occupied there is nowhere to put
--     the weapon (mid-rack gaps are never filled)
------------------------------------------------------------------

-- 4^0 .. 4^15: a board is 16 slots encoded as a base-4 integer.
local POW4 = {}
do
    local value = 1
    for i = 0, 15 do
        POW4[i] = value
        value = value * 4
    end
end

local function SlotIndex(rack, slot)
    return (rack - 1) * 4 + (slot - 1)
end

local function GetSlot(state, rack, slot)
    return math.floor(state / POW4[SlotIndex(rack, slot)]) % 4
end

local function EncodeBoard(board)
    local state = 0
    for rack = 1, 4 do
        for slot = 1, 4 do
            state = state + (board[rack][slot] or 0) * POW4[SlotIndex(rack, slot)]
        end
    end
    return state
end

local function BottomSlot(state, rack)
    for slot = 4, 1, -1 do
        if GetSlot(state, rack, slot) ~= 0 then
            return slot
        end
    end
    return nil
end

local function IsGoalState(state)
    local empty = 0
    local full = {}

    for rack = 1, 4 do
        local bottom = BottomSlot(state, rack)
        if not bottom then
            empty = empty + 1
        else
            if bottom ~= 4 then
                return false -- partly filled rack
            end
            local code = GetSlot(state, rack, 1)
            if code == 0 then
                return false
            end
            for slot = 2, 4 do
                if GetSlot(state, rack, slot) ~= code then
                    return false
                end
            end
            if full[code] then
                return false
            end
            full[code] = true
        end
    end

    return empty == 1 and full[SLOT_SWORD] and full[SLOT_SPEAR] and full[SLOT_AXE]
end

---@param board table 4 racks x 4 slot codes
---@return string|nil chain
---@return integer|nil moveCount
---@return string|nil error
---@return integer|nil visited
local function SolveBoard(board)
    local counts = { [0] = 0, [1] = 0, [2] = 0, [3] = 0 }
    for rack = 1, 4 do
        for slot = 1, 4 do
            local code = board[rack][slot] or 0
            if code < 0 or code > 3 then
                return nil, nil, ('Invalid weapon code in rack %d slot %d'):format(rack, slot)
            end
            counts[code] = counts[code] + 1
        end
    end

    if counts[SLOT_SWORD] ~= 4 or counts[SLOT_SPEAR] ~= 4 or counts[SLOT_AXE] ~= 4 then
        return nil, nil, ('Need exactly 4 of each weapon (Sword %d/4, Spear %d/4, Axe %d/4)'):format(
            counts[SLOT_SWORD], counts[SLOT_SPEAR], counts[SLOT_AXE])
    end

    local start = EncodeBoard(board)
    if IsGoalState(start) then
        return '', 0, nil, 0
    end

    local queue = { start }
    local head, tail = 1, 1
    local parent = { [start] = -1 }
    local moveSrc, moveDst, moveCode = {}, {}, {}
    local limit = Config.maxSolveStates

    while head <= tail do
        local current = queue[head]
        head = head + 1

        local bottoms, bottomCodes = {}, {}
        for rack = 1, 4 do
            local bottom = nil
            for slot = 4, 1, -1 do
                local code = GetSlot(current, rack, slot)
                if code ~= 0 then
                    bottom = slot
                    bottomCodes[rack] = code
                    break
                end
            end
            bottoms[rack] = bottom
        end

        for src = 1, 4 do
            local srcBottom = bottoms[src]
            if srcBottom then
                local code = bottomCodes[src]
                local srcKey = SlotIndex(src, srcBottom)

                for dst = 1, 4 do
                    if dst ~= src then
                        local dstBottom = bottoms[dst]
                        local dstSlot

                        if not dstBottom then
                            dstSlot = 1                      -- empty rack -> top
                        elseif dstBottom < 4 then
                            dstSlot = dstBottom + 1          -- directly below bottom weapon
                        end

                        if dstSlot and (not dstBottom or bottomCodes[dst] == code) then
                            local nextState = current
                                - code * POW4[srcKey]
                                + code * POW4[SlotIndex(dst, dstSlot)]

                            if parent[nextState] == nil then
                                parent[nextState] = current
                                moveSrc[nextState] = src
                                moveDst[nextState] = dst
                                moveCode[nextState] = code

                                if IsGoalState(nextState) then
                                    local reversed = {}
                                    local node = nextState
                                    while node ~= start do
                                        reversed[#reversed + 1] = {
                                            src = moveSrc[node],
                                            dst = moveDst[node],
                                            code = moveCode[node],
                                        }
                                        node = parent[node]
                                    end

                                    local parts = {}
                                    local stepNo = 0
                                    for i = #reversed, 1, -1 do
                                        local move = reversed[i]
                                        stepNo = stepNo + 1
                                        parts[#parts + 1] = ('%d: R%d%s>R%d'):format(
                                            stepNo, move.src, SLOT_ABBREV[move.code], move.dst)
                                    end

                                    return table.concat(parts, ', '), #reversed, nil, tail
                                end

                                tail = tail + 1
                                queue[tail] = nextState
                                if tail > limit then
                                    return nil, nil, ('No solution found (searched %d states)'):format(limit), limit
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    return nil, nil, ('No solution found (searched %d states)'):format(tail), tail
end

local function ClearSolveResult()
    State.solvedChain = ''
    State.solveInfo = ''
    State.solveError = ''
end

local function ClearBoard()
    for rack = 1, 4 do
        for slot = 1, 4 do
            State.board[rack][slot] = SLOT_EMPTY
        end
    end
    ClearSolveResult()
    State.status = 'Board cleared'
    Log('Board cleared')
end

local function BoardCounts()
    local counts = { [0] = 0, [1] = 0, [2] = 0, [3] = 0 }
    for rack = 1, 4 do
        for slot = 1, 4 do
            local code = State.board[rack][slot] or 0
            counts[code] = counts[code] + 1
        end
    end
    return counts
end

------------------------------------------------------------------
-- Safeguards
--
-- The rack actions rely on inventory state changing exactly as expected.
-- These helpers detect the common failure modes (wrong gear already in the
-- primary slot, an item left on the cursor, stun/root/mez blocking movement
-- or clicks, or the door never becoming the target) and stop the chain with
-- a clear message instead of compounding the error.
------------------------------------------------------------------

--- Polls predicate() until it returns true or timeoutMs elapses.
local function WaitUntil(predicate, timeoutMs, intervalMs)
    local deadline = mq.gettime() + (timeoutMs or Config.actionTimeout)
    repeat
        local ok, result = pcall(predicate)
        if ok and result then
            return true
        end
        mq.delay(intervalMs or Config.inventoryPoll)
    until mq.gettime() >= deadline
    return false
end

--- Item name in an equipment slot (13 = primary, 14 = offhand/secondary),
--- or nil when the slot is empty.
-- Use direct Me.Inventory(slot).Name()/ID() access (same pattern as other
-- scripts in this tree); treating the slot TLO as a callable object is unreliable.
local function EquippedItemName(slot)
    local ok, name = pcall(function()
        local item = mq.TLO.Me.Inventory(slot)
        if item == nil then
            return nil
        end
        local id = item.ID()
        if id == nil or tonumber(id) == 0 then
            return nil
        end
        local n = item.Name()
        if n == nil then
            return nil
        end
        n = tostring(n)
        if n == '' or n == 'NULL' then
            return nil
        end
        return n
    end)
    if not ok or name == nil or name == '' or name == 'NULL' then
        return nil
    end
    return name
end

local function PrimaryItemName()
    return EquippedItemName(13)
end

local function SecondaryItemName()
    return EquippedItemName(14)
end

--- True when anything is equipped in the weapon slots.  These slots must be
--- empty for the rack pickup/place flow to work.
local function WeaponSlotsOccupied()
    return PrimaryItemName() ~= nil or SecondaryItemName() ~= nil
end

--- Which TLO path produced the last CursorItemName() result:
--- 'direct' (Cursor.Name()), 'object' (Cursor() fallback), 'empty', or 'error'.
local LastCursorPath = 'untested'

--- Item name on the cursor, or nil when the cursor is empty.
-- Prefer direct Cursor.Name()/Cursor.ID() TLO access.  Some builds also expose
-- Cursor() as an item object; fall back to that when the direct form is empty.
local function CursorItemName()
    LastCursorPath = 'empty'
    local ok, name = pcall(function()
        local n = mq.TLO.Cursor.Name()
        local viaObject = false
        if n == nil or n == '' or tostring(n) == 'NULL' then
            ---@type any
            local item = mq.TLO.Cursor()
            if item ~= nil then
                viaObject = true
                local okId, id = pcall(function() return item.ID() end)
                if okId and (id == nil or tonumber(id) == 0) then
                    return nil
                end
                local okName, n2 = pcall(function() return item.Name() end)
                if okName then n = n2 end
            end
        end
        if n == nil then
            return nil
        end
        n = tostring(n)
        if n == '' or n == 'NULL' then
            return nil
        end
        LastCursorPath = viaObject and 'object' or 'direct'
        return n
    end)
    if not ok then
        LastCursorPath = 'error'
    end
    if not ok or name == nil or name == '' or name == 'NULL' then
        return nil
    end
    return name
end

--- Raw cursor TLO values for troubleshooting when detection fails.
local function CursorDebug()
    local parts = {}
    local function add(label, fn)
        local ok, value = pcall(fn)
        parts[#parts + 1] = ('%s=%s'):format(label, tostring(ok and value or 'error'))
    end
    add('name', function() return mq.TLO.Cursor.Name() end)
    add('id', function() return mq.TLO.Cursor.ID() end)
    add('item', function()
        ---@type any
        local item = mq.TLO.Cursor()
        if item == nil then return 'nil' end
        return tostring(item.Name())
    end)
    return table.concat(parts, ' ')
end

local function PrimaryIsEmpty()
    return PrimaryItemName() == nil
end

--- True when neither the primary slot nor the cursor holds anything.
local function HandsEmpty()
    return PrimaryIsEmpty() and CursorItemName() == nil
end

local function SameName(a, b)
    if not a or not b then
        return false
    end
    return a:lower() == b:lower()
end

--- True when the primary slot holds this step's weapon (e.g. "Manor Axe").
local function PrimaryHoldsWeapon(step)
    return SameName(PrimaryItemName(), WEAPON_NAME[step.weapon])
end

--- True when the cursor holds this step's weapon.
local function CursorHoldsWeapon(step)
    return SameName(CursorItemName(), WEAPON_NAME[step.weapon])
end

--- Issues /autoinventory and waits for the weapon to reach the primary slot.
--- The command can be ignored when fired too soon after an item lands on the
--- cursor (the server is still finishing the pickup), so it is re-issued every
--- Config.equipReissue ms while the weapon remains on the cursor.  Returns
--- true once PrimaryHoldsWeapon(step), plus the elapsed ms.
local function EquipCursorWeapon(step)
    mq.cmd('/autoinventory')

    local start = mq.gettime()
    local deadline = start + Config.actionTimeout
    local nextReissue = start + Config.equipReissue

    repeat
        if PrimaryHoldsWeapon(step) then
            return true, mq.gettime() - start
        end
        if mq.gettime() >= nextReissue and CursorHoldsWeapon(step) then
            mq.cmd('/autoinventory')
            nextReissue = mq.gettime() + Config.equipReissue
        end
        mq.delay(Config.inventoryPoll)
    until mq.gettime() >= deadline

    return PrimaryHoldsWeapon(step), mq.gettime() - start
end

--- Stops the running chain and records why.  The chain is left paused for
--- operator intervention (mq2boxr is NOT resumed), so a half-finished weapon
--- move does not hand control back to automation.
local function AbortChain(fmt, ...)
    local msg = select('#', ...) > 0 and string.format(fmt, ...) or tostring(fmt)
    State.running = false
    State.aborted = true
    State.status = 'Paused for intervention: ' .. msg
    Echo('%s', msg)
    Echo('mq2boxr is paused - fix the issue, then rerun (or /boxr unpause)')
    Log('%s', msg)
end

--- Stunned, mezzed, feigned or rooted characters cannot move or click safely.
local function CannotAct()
    local checks = {
        function() return mq.TLO.Me.Stunned() end,
        function() return mq.TLO.Me.Mezzed() end,
        function() return mq.TLO.Me.Feigning() end,
        function() return mq.TLO.Me.Rooted() end,
    }
    for _, check in ipairs(checks) do
        local ok, value = pcall(check)
        if ok and value then
            return true
        end
    end
    return false
end

local function WaitUntilCanAct(label)
    if WaitUntil(function() return not CannotAct() end, Config.actionTimeout, 200) then
        return true
    end
    AbortChain('%s: character is stunned/rooted/mezzed', label)
    return false
end

------------------------------------------------------------------
-- Action hooks
--
-- Each hook receives the parsed step:
--     step.index  -- 1-based position in the chain
--     step.src    -- source rack number
--     step.dst    -- destination rack number
--     step.weapon -- 'axe' | 'sword' | 'spear'
--     step.label  -- 'Axe' | 'Sword' | 'Spear'
--     step.raw    -- original step text, e.g. 'R2Ax>R4'
--
-- Rack numbers are translated to their in-game switch/door id through
-- RACK_SWITCH, so pickup uses step.src and place uses step.dst.
------------------------------------------------------------------

--- Navigate to a switch/door id, make it the door target, and click it.
--- Returns true when the click was issued (target confirmed).
local function NavigateToSwitch(switch, label)
    local startTime = mq.gettime()

    mq.cmdf('/nav door id %d', switch)

    -- Target the door up-front (best effort) so DoorTarget.Distance() is
    -- readable while nav runs; the targeting loop below re-issues it anyway.
    pcall(function() mq.cmdf('/doortarget id %d', switch) end)

    -- /nav door can stay "active" while the character stands still a couple of
    -- feet short of the mesh point (common between racks on the same wall),
    -- and BL.WaitForNav would sit out the full timeout.  Treat sustained
    -- stillness as arrival when close to the door, and bail out early when
    -- stuck far away so the attempt retry can re-nav instead of burning 60 s.
    mq.delay(100, function() return mq.TLO.Navigation.Active() end)

    local navDeadline = mq.gettime() + 60000
    local stillSince = nil
    repeat
        if not mq.TLO.Navigation.Active() then
            break
        end

        local still = false
        pcall(function() still = mq.TLO.Me.Moving() == false end)

        if still then
            stillSince = stillSince or mq.gettime()
            local stillFor = mq.gettime() - stillSince

            local dist = nil
            pcall(function() dist = tonumber(mq.TLO.DoorTarget.Distance()) end)
            local close = dist ~= nil and dist <= Config.navArriveDistance

            if (close and stillFor >= Config.navStallMs)
                    or (not close and stillFor >= Config.navStuckMs) then
                Log('%s nav ended early (%s): dist=%s, still %d ms',
                    label, close and 'arrived close' or 'stuck far',
                    dist and ('%.1f'):format(dist) or '?', stillFor)
                break
            end
        else
            stillSince = nil
        end

        mq.delay(100)
    until mq.gettime() >= navDeadline

    local navDone = mq.gettime()

    -- Halt any residual nav so an early stall-arrival can't keep walking the
    -- character after the door click.  No-op when nav already finished.
    mq.cmd('/nav stop')

    -- Right after arriving the door can take a moment to become targetable, and
    -- a single failed /doortarget used to burn the whole targetTimeout before
    -- the move was retried from scratch.  Re-issue it while polling instead.
    local deadline = navDone + Config.targetTimeout
    local nextRetarget = 0
    local targeted = false

    repeat
        if mq.gettime() >= nextRetarget then
            mq.cmdf('/doortarget id %d', switch)
            nextRetarget = mq.gettime() + Config.retargetInterval
        end

        local ok, id = pcall(function() return mq.TLO.DoorTarget.ID() end)
        if ok and tonumber(id) == switch then
            targeted = true
            break
        end

        mq.delay(Config.inventoryPoll)
    until mq.gettime() >= deadline

    if not targeted then
        Log('Could not target %s door (switch %d) after nav %d ms, target wait %d ms',
            label, switch, math.floor(navDone - startTime),
            math.floor(mq.gettime() - navDone))
        return false
    end

    Log('%s door ready: nav %d ms, target %d ms',
        label, math.floor(navDone - startTime),
        math.floor(mq.gettime() - navDone))

    mq.delay(100)
    mq.cmd('/click left door')
    Log('Clicked %s door (switch %d)', label, switch)
    return true
end

local function NavigateToRack(step, rack)
    local switch = RACK_SWITCH[rack]
    if not switch then
        AbortChain('No switch mapped for rack %d', rack)
        return false
    end

    Log('Step %d/%d: navigating to rack %d (switch %d)',
        step.index, #State.steps, rack, switch)

    return NavigateToSwitch(switch, ('rack %d'):format(rack))
end

--- Waits for the expected weapon to land on the cursor after the rack click.
--- If the cursor is still empty after pickupSettle (the click was dropped, or
--- the rack only opened), click the same door once more before giving up.
--- Never re-clicks while anything is on the cursor, so it cannot take a second
--- item when pickup detection is merely a little late.
local function WaitForPickupCursor(step)
    local started = mq.gettime()
    local deadline = started + Config.actionTimeout
    local reclickAt = started + Config.pickupSettle
    local reclicked = false

    repeat
        if CursorHoldsWeapon(step) then
            Log('Pickup: %s on cursor after %d ms (reclick=%s, path=%s)',
                step.label, mq.gettime() - started, tostring(reclicked), LastCursorPath)
            return true
        end

        -- Something is on the cursor but not the expected weapon.  Stop and let
        -- the caller report it rather than clicking again blindly.
        if CursorItemName() then
            return false
        end

        if not reclicked and mq.gettime() >= reclickAt then
            Log('Pickup: %s not on cursor after %d ms; clicking rack again',
                step.label, math.floor(Config.pickupSettle))
            mq.cmd('/click left door')
            reclicked = true
        end

        mq.delay(Config.inventoryPoll)
    until mq.gettime() >= deadline

    return CursorHoldsWeapon(step)
end

--- One pickup attempt.  Returns true when the weapon ends up equipped in the
--- primary slot.  A weapon left on the cursor by a prior attempt is equipped
--- directly instead of clicking the rack again.
local function TryPickUp(step, attempt)
    local cursorName = CursorItemName()

    if cursorName then
        -- Something is already on the cursor.  Only autoinventory it if it is
        -- the expected weapon; otherwise stop rather than click blindly.
        if not CursorHoldsWeapon(step) then
            AbortChain('Pickup: unexpected item on cursor (%s)',
                cursorName)
            return false
        end
    else
        if not NavigateToRack(step, step.src) then
            Log('Pickup attempt %d/%d: could not use rack %d',
                attempt, Config.pickupAttempts, step.src)
            return false
        end

        if not WaitForPickupCursor(step) then
            local late = CursorItemName()
            if late and not CursorHoldsWeapon(step) then
                AbortChain('Pickup: unexpected item on cursor (%s)', late)
                return false
            end
            Log('Pickup attempt %d/%d: %s not on cursor (%s)',
                attempt, Config.pickupAttempts, step.label, CursorDebug())
            return false
        end
    end

    -- Record the actual item name so the equip and later placement are checked
    -- against the real weapon name (Manor Axe / Manor Sword / Manor Spear).
    step.itemName = CursorItemName()

    -- /autoinventory equips the cursor item in the primary slot.
    local equipped, equipMs = EquipCursorWeapon(step)
    if equipped then
        Log('Pickup: %s equipped %d ms after /autoinventory',
            step.label, equipMs)
        return true
    end

    Log('Pickup attempt %d/%d: %s not equipped (primary=%s, cursor=%s)',
        attempt, Config.pickupAttempts, step.label,
        tostring(PrimaryItemName()), tostring(CursorItemName()))
    return false
end

local function PickUpWeapon(step)
    Log('Step %d/%d: pick up %s from rack %d (switch %d)',
        step.index, #State.steps, step.label, step.src, RACK_SWITCH[step.src] or -1)

    -- The primary slot must be empty or /autoinventory will not equip the
    -- weapon we just took off the rack.
    if not WaitUntil(PrimaryIsEmpty, Config.actionTimeout, Config.inventoryPoll) then
        AbortChain('Primary slot is not empty (%s)',
            tostring(PrimaryItemName()))
        return
    end

    -- A leftover cursor item makes the rack click unreliable.
    local cursorItem = CursorItemName()
    if cursorItem then
        AbortChain('Cursor already holds %s', cursorItem)
        return
    end

    for attempt = 1, Config.pickupAttempts do
        if not State.running then return end
        if not WaitUntilCanAct('pickup') then return end

        if TryPickUp(step, attempt) then
            Log('Step %d/%d: picked up %s', step.index, #State.steps, step.itemName)
            mq.delay(Config.pickupDelay)
            return
        end

        if not State.running then return end
        if attempt < Config.pickupAttempts then
            Echo('Pickup %s failed (attempt %d/%d); retrying',
                step.label, attempt, Config.pickupAttempts)
            mq.delay(Config.retryDelay)
        end
    end

    AbortChain('Pickup failed after %d attempts: %s',
        Config.pickupAttempts, step.label)
end

--- One place attempt.  Returns true when both hands are empty afterwards.
local function TryPlace(step, attempt)
    -- Recover the weapon from the cursor if a prior attempt left it there.
    if not PrimaryHoldsWeapon(step) and CursorHoldsWeapon(step) then
        EquipCursorWeapon(step)
    end

    if not PrimaryHoldsWeapon(step) then
        Log('Place attempt %d/%d: %s not held (primary=%s, cursor=%s)',
            attempt, Config.placeAttempts, step.label,
            tostring(PrimaryItemName()), tostring(CursorItemName()))
        return false
    end

    if not NavigateToRack(step, step.dst) then
        Log('Place attempt %d/%d: could not use rack %d',
            attempt, Config.placeAttempts, step.dst)
        return false
    end

    mq.delay(Config.placeDelay)

    -- Confirm the rack accepted the weapon (both hands empty again).
    if WaitUntil(HandsEmpty, Config.actionTimeout, Config.inventoryPoll) then
        return true
    end

    Log('Place attempt %d/%d: %s still held (primary=%s, cursor=%s)',
        attempt, Config.placeAttempts, step.label,
        tostring(PrimaryItemName()), tostring(CursorItemName()))
    return false
end

local function PlaceWeapon(step)
    Log('Step %d/%d: place %s into rack %d (switch %d)',
        step.index, #State.steps, step.label, step.dst, RACK_SWITCH[step.dst] or -1)

    -- The weapon we picked up must still be equipped in primary before the
    -- destination click will place it.  If a prior attempt left it on the
    -- cursor, bring it back with /autoinventory (re-issued until it lands).
    if not PrimaryHoldsWeapon(step) and CursorHoldsWeapon(step)
            and not EquipCursorWeapon(step) then
        AbortChain('Cannot place %s: cursor weapon did not equip (primary=%s, cursor=%s)',
            step.label, tostring(PrimaryItemName()), tostring(CursorItemName()))
        return
    end

    if not WaitUntil(function() return PrimaryHoldsWeapon(step) end,
            Config.actionTimeout, Config.inventoryPoll) then
        AbortChain('Cannot place %s: not held (primary=%s, cursor=%s)',
            step.label, tostring(PrimaryItemName()), tostring(CursorItemName()))
        return
    end

    for attempt = 1, Config.placeAttempts do
        if not State.running then return end
        if not WaitUntilCanAct('place') then return end

        if TryPlace(step, attempt) then
            Log('Step %d/%d: placed %s', step.index, #State.steps, step.label)
            return
        end

        if not State.running then return end
        if attempt < Config.placeAttempts then
            Echo('Place %s failed (attempt %d/%d); retrying',
                step.label, attempt, Config.placeAttempts)
            mq.delay(Config.retryDelay)
        end
    end

    AbortChain('Place failed after %d attempts: %s',
        Config.placeAttempts, step.label)
end

------------------------------------------------------------------
-- Runner
------------------------------------------------------------------

local function WaitIfPaused()
    if not State.paused then
        return
    end

    local previousStatus = State.status
    State.status = 'Paused'
    Log('Paused')
    Echo('Paused')

    while State.paused and State.running do
        mq.delay(Config.pollDelay)
    end

    if State.running then
        State.status = previousStatus
        Log('Resumed')
        Echo('Resumed')
    end
end

local function RunChain()
    if State.running or #State.steps == 0 then
        return
    end

    State.running = true
    State.paused = false
    State.aborted = false
    State.currentStep = 0
    State.runStart = mq.gettime()
    State.status = 'Running'

    Log('Starting %d-step chain', #State.steps)
    Echo('Starting %d-step chain', #State.steps)

    mq.cmd('/boxr pause')
    State.boxrPausedByUs = true

    for _, step in ipairs(State.steps) do
        if not State.running then break end
        WaitIfPaused()
        if not State.running then break end

        State.currentStep = step.index
        State.status = ('Running - step %d/%d'):format(step.index, #State.steps)

        PickUpWeapon(step)
        if not State.running then break end

        WaitIfPaused()
        if not State.running then break end

        PlaceWeapon(step)
    end

    local completed = State.running
    local runElapsed = State.runStart and (mq.gettime() - State.runStart) / 1000 or nil
    State.runStart = nil
    State.running = false
    State.paused = false

    if State.aborted then
        -- A safeguard tripped: leave mq2boxr paused so the operator can fix
        -- the half-finished move before automation resumes.
        if runElapsed then
            Log('Chain aborted after %.1f s', runElapsed)
        end
        Echo('Chain paused for intervention; mq2boxr left paused')
    else
        mq.cmd('/boxr unpause')
        State.boxrPausedByUs = false

        if completed then
            State.status = runElapsed and ('Finished in %.1f s'):format(runElapsed) or 'Finished'
            Log('Chain finished')
            Echo('Chain finished')
        end
    end
end

local function StopChain()
    State.pendingStart = false

    if State.running then
        State.running = false
        State.paused = false
        State.runStart = nil
        State.status = 'Stopped'
        Log('Stopped')
        Echo('Stopped')
    end
end

local function LoadChain(text, autoStart)
    if State.running then
        Echo('Stop the current chain before loading another one')
        return
    end

    text = tostring(text or '')
    local steps, errors = ParseChain(text)

    State.input = text
    State.steps = steps
    State.parseErrors = errors
    State.currentStep = 0

    if #steps > 0 then
        State.status = ('Parsed %d step(s)'):format(#steps)
        Log('Parsed %d step(s)', #steps)
        Echo('Parsed %d step(s)', #steps)
    else
        State.status = 'Nothing parsed'
        Log('No steps found in input')
        Echo('No steps found in input')
    end

    for _, err in ipairs(errors) do
        Log('Parse warning: %s', err)
        Echo('Parse warning: %s', err)
    end

    if autoStart and #steps > 0 then
        State.pendingStart = true
    end
end

local function RequestStart()
    if State.running then
        return
    end

    if #State.steps == 0 then
        if State.input:match('%S') then
            LoadChain(State.input, true)
        else
            Echo('Nothing to run - parse a chain first')
        end
        return
    end

    State.pendingStart = true
end

--- Clicks the puzzle reset switch (360), which restores the initial layout and
--- removes any weapon from the cursor/primary slot, then makes the parsed chain
--- ready to run from step 1.  Safe to call by hand; nothing here is a chain
--- step.  Pass autoStart to begin the chain immediately afterwards.
local function ResetPuzzle(autoStart)
    if State.running then
        Echo('Stop the running chain before resetting the puzzle')
        return
    end

    Log('Clicking puzzle reset switch %d', RESET_SWITCH)
    Echo('Clicking puzzle reset switch %d', RESET_SWITCH)

    if not NavigateToSwitch(RESET_SWITCH, 'puzzle reset') then
        State.status = 'Reset switch not targeted'
        Echo('Could not target the reset switch (%d)', RESET_SWITCH)
        return
    end

    -- The reset restores the racks and clears anything in the cursor/primary
    -- slot; give it a moment to apply before the chain starts.
    mq.delay(Config.resetDelay)
    WaitUntil(HandsEmpty, Config.actionTimeout, Config.inventoryPoll)

    -- Restart bookkeeping so the next run begins at step 1.
    State.currentStep = 0
    State.paused = false
    State.aborted = false

    if HandsEmpty() then
        State.status = 'Puzzle reset - ready to run from step 1'
        Log('Puzzle reset complete; chain will restart at step 1')
        Echo('Puzzle reset complete; chain will restart at step 1')
    else
        State.status = 'Puzzle reset - warning: still holding an item'
        Echo('Warning: still holding (primary=%s, cursor=%s) after reset',
            tostring(PrimaryItemName()), tostring(CursorItemName()))
        Log('Reset finished but still holding primary=%s cursor=%s',
            tostring(PrimaryItemName()), tostring(CursorItemName()))
    end

    if autoStart and #State.steps > 0 then
        RequestStart()
    end
end

--- Queue a reset so the blocking nav/click happens in the main loop rather
--- than inside an ImGui draw callback.
local function RequestReset(autoStart)
    if State.running then
        Echo('Stop the running chain before resetting the puzzle')
        return
    end

    State.pendingReset = true
    State.pendingResetRun = autoStart and true or false
end

local function SolveCurrentBoard()
    if State.running then
        Echo('Stop the running chain before solving')
        return
    end

    ClearSolveResult()

    local chain, moveCount, err, visited = SolveBoard(State.board)
    if not chain then
        State.solveError = err or 'No solution found'
        Log('Solver: %s', State.solveError)
        Echo('Solver: %s', State.solveError)
        return
    end

    State.solvedChain = chain
    if moveCount == 0 then
        State.solveInfo = 'Board is already solved.'
        State.input = ''
        State.steps = {}
        State.parseErrors = {}
        State.currentStep = 0
        State.status = State.solveInfo
    else
        State.solveInfo = ('Solved in %d move(s)'):format(moveCount)
        if visited then
            State.solveInfo = State.solveInfo .. (' (%d states searched)'):format(visited)
        end
        LoadChain(chain, false)
        State.status = State.solveInfo
    end

    State.tabRequest = 'runner'
    Log('Solver: %s', State.solveInfo)
    Echo('Solver: %s', State.solveInfo)
end

------------------------------------------------------------------
-- UI
------------------------------------------------------------------

local function DrawStepList()
    if #State.steps == 0 then
        imgui.TextDisabled('No steps parsed yet.')
        return
    end

    local lineHeight = imgui.GetTextLineHeightWithSpacing()
    local height = math.min(#State.steps, 12) * lineHeight + 8

    imgui.BeginChild('##steps', -1, height, ImGuiChildFlags.Border)
    for _, step in ipairs(State.steps) do
        local line = ('%2d. %-5s  R%d -> R%d'):format(step.index, step.label, step.src, step.dst)

        if State.running and step.index == State.currentStep then
            imgui.TextColored(0.35, 1.00, 0.35, 1.00, '>> ' .. line)
        elseif State.status == 'Finished' or step.index < State.currentStep then
            imgui.TextDisabled('   ' .. line)
        else
            imgui.Text('   ' .. line)
        end
    end
    imgui.EndChild()
end

local function DrawLog()
    local lineHeight = imgui.GetTextLineHeightWithSpacing()

    if imgui.SmallButton('Copy Log') then
        imgui.SetClipboardText(table.concat(State.log, '\n'))
        Echo('Log copied to clipboard (%d lines)', #State.log)
    end
    imgui.SameLine()
    imgui.TextDisabled('%d lines', #State.log)

    imgui.BeginChild('##log', -1, lineHeight * 7, ImGuiChildFlags.Border)
    for _, line in ipairs(State.log) do
        imgui.TextUnformatted(line)
    end
    if State.logDirty then
        imgui.SetScrollHereY(1.0)
        State.logDirty = false
    end
    imgui.EndChild()
end

local function ColorButton(label, code, width, height, selected)
    local color = SLOT_COLOR[code]
    local pushed = 0

    if color then
        local alpha = selected and 1.0 or 0.55
        imgui.PushStyleColor(ImGuiCol.Button, color[1], color[2], color[3], alpha)
        imgui.PushStyleColor(ImGuiCol.ButtonHovered,
            math.min(1.0, color[1] + 0.15), math.min(1.0, color[2] + 0.15),
            math.min(1.0, color[3] + 0.15), 1.0)
        imgui.PushStyleColor(ImGuiCol.ButtonActive,
            math.min(1.0, color[1] + 0.25), math.min(1.0, color[2] + 0.25),
            math.min(1.0, color[3] + 0.25), 1.0)
        pushed = 3
    elseif selected then
        imgui.PushStyleColor(ImGuiCol.Button, 0.42, 0.42, 0.42, 1.0)
        imgui.PushStyleColor(ImGuiCol.ButtonHovered, 0.52, 0.52, 0.52, 1.0)
        imgui.PushStyleColor(ImGuiCol.ButtonActive, 0.62, 0.62, 0.62, 1.0)
        pushed = 3
    end

    local clicked = imgui.Button(label, width, height)
    if pushed > 0 then
        imgui.PopStyleColor(pushed)
    end
    return clicked
end

-- Click order: Sword -> Axe -> Spear -> Empty -> Sword ...
local function NextSlotCode(code)
    if code == SLOT_SWORD then
        return SLOT_AXE
    elseif code == SLOT_AXE then
        return SLOT_SPEAR
    elseif code == SLOT_SPEAR then
        return SLOT_EMPTY
    end
    return SLOT_SWORD
end

--- Draw the solved chain with lime-green step numbers and explicit wrapping.
--- SameLine(0, 0) pins text to one line and defeats ImGui's own wrapping, so
--- measure each move against the available width and break at move boundaries.
local function DrawSolvedChain()
    local numberColor = { 0.60, 1.00, 0.20, 1.00 }

    local moves = {}
    for part in State.solvedChain:gmatch('[^,]+') do
        part = part:match('^%s*(.-)%s*$')
        if part ~= '' then
            moves[#moves + 1] = part
        end
    end

    if #moves == 0 then
        return
    end

    local availWidth = imgui.GetContentRegionAvail()
    local lineWidth = 0
    local firstOnLine = true

    for index, move in ipairs(moves) do
        local suffix = (index < #moves) and ', ' or ''
        local number, rest = move:match('^(%d+:)%s*(.*)$')

        if not number then
            number = ''
            rest = move
        end

        local label = (number ~= '') and (number .. ' ' .. rest) or rest
        local unitWidth = imgui.CalcTextSize(label .. suffix)

        -- Break before this move instead of letting the line run off-screen.
        if not firstOnLine and lineWidth + unitWidth > availWidth then
            firstOnLine = true
            lineWidth = 0
        end

        if not firstOnLine then
            imgui.SameLine(0, 0)
        end

        if number ~= '' then
            imgui.TextColored(numberColor[1], numberColor[2], numberColor[3], numberColor[4], number)
            imgui.SameLine(0, 0)
            imgui.TextUnformatted(' ' .. rest .. suffix)
        else
            imgui.TextUnformatted(rest .. suffix)
        end

        lineWidth = lineWidth + unitWidth
        firstOnLine = false
    end
end

local function DrawWeaponSlotWarning()
    -- Hidden while a chain runs: the primary slot legitimately holds the
    -- weapon being moved for most of the run.
    if State.running or not WeaponSlotsOccupied() then
        return
    end
    imgui.SetWindowFontScale(1.3)
    imgui.TextColored(1.00, 0.85, 0.20, 1.00,
        'WARNING: You have weapons equipped. REMOVE!')
    imgui.SetWindowFontScale(1.0)
end

local function DrawBoardTab()
    DrawWeaponSlotWarning()

    imgui.TextWrapped('Enter each rack exactly as it appears in game, top slot first. '
        .. 'Click a slot to cycle it Sword -> Axe -> Spear -> Empty. '
        .. 'Empty slots are allowed; the solver needs exactly four of each weapon.')

    imgui.Spacing()
    local counts = BoardCounts()
    local countSpecs = {
        { slot = SLOT_SWORD, label = 'Sword' },
        { slot = SLOT_SPEAR, label = 'Spear' },
        { slot = SLOT_AXE,   label = 'Axe' },
    }
    imgui.Text('Counts:')
    for i, spec in ipairs(countSpecs) do
        imgui.SameLine()
        local have = counts[spec.slot]
        if have == 4 then
            imgui.TextColored(0.45, 1.00, 0.45, 1.00, ('%s %d/4'):format(spec.label, have))
        else
            imgui.TextColored(1.00, 0.45, 0.45, 1.00, ('%s %d/4'):format(spec.label, have))
        end
    end

    imgui.Spacing()
    for rack = 1, 4 do
        if rack > 1 then
            imgui.SameLine()
        end

        imgui.BeginGroup()
        imgui.Text(('Rack %d (switch %d)'):format(rack, RACK_SWITCH[rack]))
        imgui.TextDisabled('  top')
        for slot = 1, 4 do
            local code = State.board[rack][slot] or SLOT_EMPTY
            local label = ('%-6s##slot_%d_%d'):format(SLOT_LABEL[code], rack, slot)
            if ColorButton(label, code, 138, 27, code ~= SLOT_EMPTY) then
                State.board[rack][slot] = NextSlotCode(code)
                ClearSolveResult()
            end
            if imgui.IsItemHovered() then
                local position = slot == 1 and 'top' or (slot == 4 and 'bottom' or ('slot %d'):format(slot))
                imgui.SetTooltip(('Rack %d, %s: %s (click to cycle)'):format(rack, position, SLOT_LABEL[code]))
            end
        end
        imgui.TextDisabled('  bottom')
        imgui.EndGroup()
    end

    imgui.Spacing()
    local countsOk = counts[SLOT_SWORD] == 4 and counts[SLOT_SPEAR] == 4 and counts[SLOT_AXE] == 4

    if imgui.Button('Clear Board', 120, 26) then
        ClearBoard()
    end

    imgui.SameLine()
    imgui.BeginDisabled(State.running or not countsOk)
    if imgui.Button('Solve', 120, 26) then
        SolveCurrentBoard()
    end
    imgui.EndDisabled()

    imgui.SameLine()
    imgui.BeginDisabled(State.solvedChain == '')
    if imgui.Button('Copy Chain', 120, 26) then
        imgui.SetClipboardText(State.solvedChain)
        Echo('Solution copied to clipboard')
    end
    imgui.EndDisabled()

    if not countsOk then
        imgui.TextColored(1.00, 0.45, 0.45, 1.00,
            'Board needs exactly 4 Swords, 4 Spears and 4 Axes before it can be solved.')
    end

    if State.solveError ~= '' then
        imgui.TextColored(1.00, 0.45, 0.45, 1.00, State.solveError)
    end

    if State.solveInfo ~= '' then
        imgui.TextColored(0.45, 1.00, 0.45, 1.00, State.solveInfo)
    end

    if State.solvedChain ~= '' then
        imgui.SeparatorText('Solution')
        DrawSolvedChain()
        imgui.TextDisabled('The chain is in the Runner tab, ready to parse or run.')
    end
end

-- Tooltips carry the runner explanation that used to sit above the buttons.
-- AllowWhenDisabled keeps them visible on buttons that are currently disabled.
local HOVER_ALLOW_DISABLED =
    (ImGuiHoveredFlags and ImGuiHoveredFlags.AllowWhenDisabled) or 0x00400

local function ButtonTooltip(text)
    if not imgui.IsItemHovered(HOVER_ALLOW_DISABLED) then
        return
    end

    -- Tooltip windows auto-size to their contents, so TextWrapped needs a
    -- finite wrap position or it still grows as wide as the longest line.
    imgui.BeginTooltip()
    imgui.PushTextWrapPos(imgui.GetCursorPosX() + (imgui.GetFontSize() * 42))
    imgui.TextWrapped('%s', text)
    imgui.PopTextWrapPos()
    imgui.EndTooltip()
end

local function DrawRunnerTab()
    if imgui.Button('Parse') then
        LoadChain(State.input, false)
    end
    ButtonTooltip('Reparse the current chain (the last solved or pasted one) into steps.')

    imgui.SameLine()
    if imgui.Button('Paste') then
        local clip = ClipboardText()
        if clip ~= '' then
            LoadChain(clip, false)
        else
            Echo('Clipboard is empty')
        end
    end
    ButtonTooltip('Parse a numbered chain from the clipboard, e.g.\n1: R2Ax>R4, 2: R1Sw>R2, ...')

    imgui.SameLine()
    imgui.BeginDisabled(State.running or #State.steps == 0)
    if imgui.Button('Start') then
        RequestStart()
    end
    imgui.EndDisabled()
    ButtonTooltip('Run the parsed chain from step 1. Each move navigates to the source rack, '
        .. 'clicks the weapon to your cursor, equips it, then clicks the destination rack to '
        .. 'place it. Racks: R1=336, R2=323, R3=297, R4=310. mq2boxr is paused during the run.')

    imgui.SameLine()
    imgui.BeginDisabled(not State.running)
    if imgui.Button(State.paused and 'Resume' or 'Pause') then
        State.paused = not State.paused
    end
    imgui.EndDisabled()
    ButtonTooltip(State.paused and 'Continue the paused chain at the next step.'
        or 'Hold the chain at the next step (mq2boxr stays paused).')

    imgui.SameLine()
    imgui.BeginDisabled(not State.running and not State.pendingStart)
    if imgui.Button('Stop') then
        StopChain()
    end
    imgui.EndDisabled()
    ButtonTooltip('Stop the chain and unpause mq2boxr.')

    imgui.SameLine()
    imgui.BeginDisabled(State.running)
    if imgui.Button('Reset Puzzle (360)') then
        RequestReset(false)
    end
    imgui.EndDisabled()
    ButtonTooltip('Click switch 360 to restore the initial rack layout and clear any held '
        .. 'weapon, then leave the chain ready to run from step 1. Stop a running chain first.')

    imgui.SameLine()
    imgui.BeginDisabled(State.running or #State.steps == 0)
    if imgui.Button('Reset & Run') then
        RequestReset(true)
    end
    imgui.EndDisabled()
    ButtonTooltip('Click reset switch 360, then start the parsed chain from step 1 immediately.')

    imgui.Separator()
    DrawWeaponSlotWarning()
    local statusText = State.status
    if State.runStart then
        statusText = ('%s  (%.1fs)'):format(
            statusText, (mq.gettime() - State.runStart) / 1000)
    end
    imgui.Text('Status: ' .. statusText)

    if #State.parseErrors > 0 then
        imgui.TextColored(1.00, 0.45, 0.45, 1.00,
            ('%d parse warning(s):'):format(#State.parseErrors))
        for _, err in ipairs(State.parseErrors) do
            imgui.TextColored(1.00, 0.45, 0.45, 1.00, '  - ' .. err)
        end
    end

    imgui.SeparatorText('Steps')
    DrawStepList()

    imgui.SeparatorText('Log')
    DrawLog()
end

--- Stops any running chain, releases an mq2boxr pause we own, and unloads the
--- script.  Used by the window X and /guilepuzzle end.
local function EndScript()
    if State.running then
        StopChain()
    end

    if State.boxrPausedByUs then
        mq.cmd('/boxr unpause')
        State.boxrPausedByUs = false
    end

    Echo('GuilePuzzle ended')
    mq.exit()
end

local function DrawUI()
    if not State.showWindow then
        return
    end

    imgui.SetNextWindowSize(780, 720, ImGuiCond.FirstUseEver)
    if State.resetPosition then
        imgui.SetNextWindowPos(200, 150, ImGuiCond.Always)
        State.resetPosition = false
    end
    if State.forceExpand then
        -- ImGui remembers a collapsed window in its .ini; force it open again.
        imgui.SetNextWindowCollapsed(false, ImGuiCond.Always)
        State.forceExpand = false
    end

    -- NOTE: Begin returns (open, draw). 'open' is the X-button state, 'draw'
    -- is false when the window is collapsed or clipped. Do not reverse these.
    local open, draw = imgui.Begin(SCRIPT_NAME .. '###GuilePuzzle', State.showWindow)
    if not open then
        State.showWindow = false
        imgui.End()
        EndScript()
        return
    end

    State.showWindow = open
    State.collapsed = imgui.IsWindowCollapsed()

    if draw then
        local boardFlags = State.tabRequest == 'board' and ImGuiTabItemFlags.SetSelected or 0
        local runnerFlags = State.tabRequest == 'runner' and ImGuiTabItemFlags.SetSelected or 0
        State.tabRequest = nil

        if imgui.BeginTabBar('##guiletabs') then
            if imgui.BeginTabItem('Board', nil, boardFlags) then
                DrawBoardTab()
                imgui.EndTabItem()
            end

            if imgui.BeginTabItem('Runner', nil, runnerFlags) then
                DrawRunnerTab()
                imgui.EndTabItem()
            end

            imgui.EndTabBar()
        end
    end

    imgui.End()
end

------------------------------------------------------------------
-- Slash command
------------------------------------------------------------------

local function ShowWindow(resetPosition)
    State.showWindow = true
    State.forceExpand = true
    if resetPosition then
        State.resetPosition = true
    end
end

local function HandleCommand(...)
    local args = table.concat({ ... }, ' ')
    args = args:match('^%s*(.-)%s*$') or ''
    local lower = args:lower()

    if args == '' then
        if State.showWindow and State.collapsed then
            -- A collapsed window is still "open"; expand it instead of hiding it.
            ShowWindow(false)
        else
            State.showWindow = not State.showWindow
            if State.showWindow then
                ShowWindow(false)
            end
        end
        return
    end

    if lower == 'reset' or lower == 'windowreset' then
        ShowWindow(true)
        Echo('Window reset (use resetpuzzle to click reset switch 360)')
    elseif lower == 'end' or lower == 'exit' or lower == 'endscript' then
        EndScript()
    elseif lower == 'resetpuzzle' or lower == 'reset puzzle' or lower == 'puzzlereset' then
        RequestReset(false)
    elseif lower == 'resetpuzzle run' or lower == 'reset puzzle run'
            or lower == 'puzzlereset run' or lower == 'resetpuzzle start'
            or lower == 'reset puzzle start' then
        RequestReset(true)
    elseif lower == 'start' or lower == 'run' then
        RequestStart()
    elseif lower == 'stop' then
        StopChain()
    elseif lower == 'pause' then
        if State.running then
            State.paused = true
        end
    elseif lower == 'resume' then
        State.paused = false
    elseif lower == 'solve' then
        SolveCurrentBoard()
        ShowWindow(false)
    elseif lower == 'board' or lower == 'solver' then
        State.tabRequest = 'board'
        ShowWindow(false)
    elseif lower == 'clearboard' or lower == 'clear board' or lower == 'board clear' then
        ClearBoard()
        State.tabRequest = 'board'
        ShowWindow(false)
    elseif lower == 'clear' then
        StopChain()
        State.input = ''
        State.steps = {}
        State.parseErrors = {}
        State.currentStep = 0
        State.status = 'Cleared'
        Log('Cleared')
    elseif lower == 'paste' then
        local clip = ClipboardText()
        if clip == '' then
            Echo('Clipboard is empty')
        else
            LoadChain(clip, false)
            State.tabRequest = 'runner'
            ShowWindow(false)
        end
    elseif lower == 'paste run' or lower == 'run paste' then
        local clip = ClipboardText()
        if clip == '' then
            Echo('Clipboard is empty')
        else
            LoadChain(clip, true)
            State.tabRequest = 'runner'
            ShowWindow(false)
        end
    else
        LoadChain(args, false)
        State.tabRequest = 'runner'
        ShowWindow(false)
    end
end

------------------------------------------------------------------
-- Start up
------------------------------------------------------------------

mq.imgui.init(SCRIPT_NAME, DrawUI)
mq.bind('/guilepuzzle param', HandleCommand)

Echo('Loaded - /guilepuzzle to open; /guilepuzzle solve to solve the board')

while true do
    mq.doevents()

    if State.pendingReset and not State.running then
        local runAfter = State.pendingResetRun
        State.pendingReset = false
        State.pendingResetRun = false
        ResetPuzzle(runAfter)
    elseif State.pendingStart and not State.running then
        State.pendingStart = false
        if #State.steps > 0 then
            RunChain()
        end
    end

    mq.delay(Config.pollDelay)
end
