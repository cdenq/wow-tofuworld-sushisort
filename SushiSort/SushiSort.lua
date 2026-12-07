-- Sushi Sort, Tofu Worldview edition. Bag, bank, and guild bank sorting with stack merging, plus Dump All (on the backpack while a bank is open), Dump Like, and Take Like for the bank and the open guild bank tab.
-- Original addon by the guildies of <Sushi Regular> on US-Draka (3.3.5.0, 2010). The move engine was rewritten: every step re-reads the live slots, waits for locks to clear, never leaves an item on the cursor, and stops with a reason instead of hanging.

local ADDON = "SushiSort"
local PREFIX = "|cff33ff99Sushi Sort|r: "
local BANK = BANK_CONTAINER or -1
local NUM_BAGS = NUM_BAG_SLOTS or 4
local NUM_BANK_BAGS = NUM_BANKBAGSLOTS or 7
local GBANK_SLOTS = MAX_GUILDBANK_SLOTS_PER_TAB or 98
local RECIPE = "Recipe"

-- Moves sent per round trip: sorts plan chains of moves, so they send up to 8 at once; Dump and Take moves never depend on each other, so they send every move whose slots are free. Neither waits a fixed time between steps, at the bank or the guild bank.
local BAG_DELAY = 0
local GBANK_DELAY = 0
local BAG_BATCH = 8
local GBANK_BATCH = 8
local XFER_BATCH = 200
local SETTLE = 0.5
local LOCK_TIMEOUT = 8
local CURSOR_TIMEOUT = 10
local INFO_TIMEOUT = 3
local MAX_FAILS = 3
local TOGGLE_TIMEOUT = 3
local LOCK_MARK = "[nosort]"

-- Button positions, relative to each frame's top left. Adjust here if a button overlaps the Blizzard frame.
local POS = {
    bagCheck = { 42, -25 },
    bagSort = { 138, -28 },
    bagDumpAll = { 74, -28 },
    bankCheck = { 68, -32 },
    bankSort = { 330, -45 },
    bankDumpLike = { 170, -45 },
    bankTakeLike = { 250, -45 },
    gbankSort = { 700, -42 },
    gbankDumpLike = { 540, -42 },
    gbankTakeLike = { 620, -42 },
}

SOCD_OPTIONSPANEL_TITLE = "Sushi Sort Settings"
SOCD_OPTIONSPANEL_ENABLE = "Enable Sort"
SOCD_OPTIONSPANEL_ENABLE_TIP = "Enable or disable this addon without uninstalling it."
SOCD_OPTIONSPANEL_CREDITS1 = "Sushi Sort was designed and built by the guildies of <Sushi Regular> on US-Draka."
SOCD_OPTIONSPANEL_CREDITS2 = "Tofu Worldview edition: /ss sort, /ss bank, /ss dumpall, /ss dumplike, /ss takelike, /ss stop."

local debugOn = false
local job = nil
local runner = CreateFrame("Frame")
runner:Hide()
local scanTip = nil
local uiBuilt = false
local bankBuilt = false
local gbankBuilt = false
local bagSortButton = nil
local bagDumpButton = nil
local bankIsOpen = false
local gbankIsOpen = false
local tabTextKnown = {}
local pendingSortTab = nil
local pendingToggle = nil
local UpdateBagDumpButton
local bankButtons = {}
local gbankButtons = {}

local function Print(msg)
    DEFAULT_CHAT_FRAME:AddMessage(PREFIX .. msg)
end

local function Debug(msg)
    if debugOn then
        DEFAULT_CHAT_FRAME:AddMessage("|cff888888Sushi Sort debug: " .. tostring(msg) .. "|r")
    end
end

local function Enabled()
    return SOCD == nil or SOCD.IsEnabled ~= false
end

local function IsBagChecked(bag)
    return not (SOCD and SOCD.bags and SOCD.bags[bag] == false)
end

local function SetBagChecked(bag, on)
    SOCD.bags = SOCD.bags or {}
    SOCD.bags[bag] = on and true or false
end

-- Guild bank sort locks live in the tab's Info text on the server: a tab whose text contains LOCK_MARK is not sorted by anyone's Sushi Sort. The server saves the text and sends every change to every online guild member.
local function TabText(tab)
    return (GetGuildBankText and GetGuildBankText(tab)) or ""
end

local function IsTabSortLocked(tab)
    return string.find(string.lower(TabText(tab)), LOCK_MARK, 1, true) ~= nil
end

local function RequestTabText(tab)
    if tab and QueryGuildBankText then
        QueryGuildBankText(tab)
    end
end

local function StripMark(text)
    while true do
        local s, e = string.find(string.lower(text), LOCK_MARK, 1, true)
        if not s then return text end
        if string.sub(text, e + 1, e + 1) == " " then e = e + 1 end
        text = string.sub(text, 1, s - 1) .. string.sub(text, e + 1)
    end
end

-- The mark goes first, so the server's length limit can only cut the end of the old text, never the mark.
local function WithMark(text, on)
    text = StripMark(text or "")
    if on then
        return text ~= "" and (LOCK_MARK .. " " .. text) or LOCK_MARK
    end
    return text
end

---------------------------------------------------------------------------
-- Item info
---------------------------------------------------------------------------

local function IDFromLink(link)
    return link and tonumber(string.match(link, "item:(%d+)"))
end

local function RequestItem(id)
    if scanTip and id then
        scanTip:SetOwner(WorldFrame, "ANCHOR_NONE")
        scanTip:SetHyperlink("item:" .. id)
        scanTip:Hide()
    end
end

-- Returns a table with name, quality, type, subtype, maxStack, equipSlot, or nil while the client has not cached the item.
local function ItemInfo(id)
    local name, _, quality, _, _, itype, subtype, maxStack, equipSlot = GetItemInfo(id)
    if not name then
        return nil
    end
    return { name = name, quality = quality or 0, type = itype or "", subtype = subtype or "", maxStack = maxStack or 1, equipSlot = equipSlot or "" }
end

-- Sort key: recipes form one block after everything else, by profession (alphabetical), then quality, then name. Other items keep the original order: quality (best first), type, subtype, name. Uncached items go last, by item ID. The item ID is the last field, so two keys are equal exactly when the item is the same.
local function MakeKey(id, info)
    if not info then
        return { 3, id, id = id }
    elseif info.type == RECIPE then
        return { 2, info.subtype, -info.quality, info.name, id, id = id }
    else
        return { 1, -info.quality, info.type, info.subtype, info.name, id, id = id }
    end
end

local function KeyLess(a, b)
    local n = math.max(#a, #b)
    for i = 1, n do
        local x, y = a[i], b[i]
        if x ~= y then
            if x == nil then return true end
            if y == nil then return false end
            if type(x) ~= type(y) then
                return tostring(x) < tostring(y)
            end
            return x < y
        end
    end
    return false
end

---------------------------------------------------------------------------
-- Slots: a slot is { bag = b, slot = s } or { tab = t, slot = s }
---------------------------------------------------------------------------

local function SlotName(s)
    if s.tab then
        return "tab " .. s.tab .. " slot " .. s.slot
    end
    return "bag " .. s.bag .. " slot " .. s.slot
end

local function SlotRead(s)
    local count, locked, link
    if s.tab then
        local _
        _, count, locked = GetGuildBankItemInfo(s.tab, s.slot)
        link = GetGuildBankItemLink(s.tab, s.slot)
    else
        local _
        _, count, locked, _, _, _, link = GetContainerItemInfo(s.bag, s.slot)
    end
    local id = IDFromLink(link)
    if not id then
        return nil, 0, locked and true or false
    end
    return id, count or 1, locked and true or false
end

local function SlotPickup(s)
    if s.tab then
        PickupGuildBankItem(s.tab, s.slot)
    else
        PickupContainerItem(s.bag, s.slot)
    end
end

local function SlotSplit(s, n)
    if s.tab then
        SplitGuildBankItem(s.tab, s.slot, n)
    else
        SplitContainerItem(s.bag, s.slot, n)
    end
end

local function BagType(bag)
    if bag == BANK or bag == 0 then
        return 0
    end
    local _, bagType = GetContainerNumFreeSlots(bag)
    return bagType or 0
end

-- Can this item go into this slot's container (special bags hold only their own family, and never other bags)?
local function CanPut(id, info, s)
    if s.tab then
        return true
    end
    local bagType = BagType(s.bag)
    if bagType == 0 then
        return true
    end
    if info and info.equipSlot == "INVTYPE_BAG" then
        return false
    end
    local family = GetItemFamily(id)
    return family ~= nil and bit.band(family, bagType) > 0
end

-- Items the guild bank refuses: soulbound, quest, account bound, conjured.
local REFUSE_LINES = nil
local function GuildBankRefuses(s)
    if not scanTip or s.tab then
        return false
    end
    if not REFUSE_LINES then
        REFUSE_LINES = {}
        for _, v in ipairs({ ITEM_SOULBOUND or "Soulbound", ITEM_BIND_QUEST or "Quest Item", ITEM_BIND_TO_ACCOUNT or "Account Bound", ITEM_CONJURED or "Conjured Item" }) do
            REFUSE_LINES[v] = true
        end
    end
    scanTip:SetOwner(WorldFrame, "ANCHOR_NONE")
    scanTip:SetBagItem(s.bag, s.slot)
    local refused = false
    for i = 1, scanTip:NumLines() do
        local line = _G[scanTip:GetName() .. "TextLeft" .. i]
        local text = line and line:GetText()
        if text and REFUSE_LINES[text] then
            refused = true
            break
        end
    end
    scanTip:Hide()
    return refused
end

---------------------------------------------------------------------------
-- Scopes
---------------------------------------------------------------------------

local function BagSlots(bag, list)
    for i = 1, GetContainerNumSlots(bag) or 0 do
        table.insert(list, { bag = bag, slot = i })
    end
end

local function InventoryBags()
    local bags = {}
    for bag = 0, NUM_BAGS do
        if (GetContainerNumSlots(bag) or 0) > 0 and IsBagChecked(bag) then
            table.insert(bags, bag)
        end
    end
    return bags
end

local function BankBags()
    local bags = {}
    if IsBagChecked(BANK) then
        table.insert(bags, BANK)
    end
    for bag = NUM_BAGS + 1, NUM_BAGS + NUM_BANK_BAGS do
        if (GetContainerNumSlots(bag) or 0) > 0 and IsBagChecked(bag) then
            table.insert(bags, bag)
        end
    end
    return bags
end

local function SlotsOf(bags)
    local list = {}
    for _, bag in ipairs(bags) do
        BagSlots(bag, list)
    end
    return list
end

-- Groups bags by bag type (normal bags together, each special bag type together), in bag order.
local function GroupsOf(bags)
    local groups, byType = {}, {}
    for _, bag in ipairs(bags) do
        local t = BagType(bag)
        if not byType[t] then
            byType[t] = {}
            table.insert(groups, byType[t])
        end
        BagSlots(bag, byType[t])
    end
    return groups
end

local function TabSlots(tab)
    local list = {}
    for i = 1, GBANK_SLOTS do
        table.insert(list, { tab = tab, slot = i })
    end
    return list
end

---------------------------------------------------------------------------
-- Snapshot: live contents of a list of slots
---------------------------------------------------------------------------

local function Snapshot(slots)
    local snap = { uncached = false }
    for i, s in ipairs(slots) do
        local id, count, locked = SlotRead(s)
        local e = { slot = s, id = id, count = count, locked = locked }
        if id then
            e.info = ItemInfo(id)
            if not e.info then
                snap.uncached = true
                RequestItem(id)
            end
        end
        snap[i] = e
    end
    return snap
end

---------------------------------------------------------------------------
-- Jobs. Each job's Next(job) reads the live slots and returns a batch of actions ({ src, dst, count }) planned from that one read, "wait", or nil when finished. The next batch is planned from a fresh read only after this one has landed, so loot, a player's own clicks, or a slow server never leave the job working from a stale plan.
---------------------------------------------------------------------------

-- Planners work on a snapshot (a copy of the slots' contents) and return one move by snapshot index; Simulate applies that move to the snapshot the way the server would (AzerothCore's swap and merge rules), so the next move can be planned without waiting for the server.

local function ClearEntry(e)
    e.id, e.count, e.info, e.key = nil, 0, nil, nil
end

local function Simulate(snapA, ai, snapB, bi, n)
    local a, b = snapA[ai], snapB[bi]
    if n and b.id == a.id then
        b.count = b.count + n
        a.count = a.count - n
        if a.count <= 0 then ClearEntry(a) end
    elseif n and not b.id then
        b.id, b.count, b.info = a.id, n, a.info
        a.count = a.count - n
        if a.count <= 0 then ClearEntry(a) end
    else
        a.id, b.id = b.id, a.id
        a.count, b.count = b.count, a.count
        a.info, b.info = b.info, a.info
        a.key, b.key = nil, nil
    end
end

-- Next move inside one sort group: merge two partial stacks of the same item (the last onto the first), else put the right item into the first out-of-order slot. Two stacks of the same item are never swapped with each other.
local function PlanSort(snap)
    local partials = {}
    for i, e in ipairs(snap) do
        if e.id and e.info and e.info.maxStack > 1 and e.count < e.info.maxStack then
            partials[e.id] = partials[e.id] or {}
            table.insert(partials[e.id], i)
        end
    end
    for i, e in ipairs(snap) do
        local p = e.id and partials[e.id]
        if p and #p >= 2 and p[1] == i then
            local di, si = p[1], p[#p]
            local dst, src = snap[di], snap[si]
            local n = math.min(src.count, dst.info.maxStack - dst.count)
            return { si = si, di = di, n = n, count = (n < src.count) and n or nil, what = "merge" }
        end
    end
    local keys = {}
    for _, e in ipairs(snap) do
        if e.id then
            e.key = e.key or MakeKey(e.id, e.info)
            table.insert(keys, e.key)
        end
    end
    table.sort(keys, KeyLess)
    for i, e in ipairs(snap) do
        local wantId = keys[i] and keys[i].id
        if e.id ~= wantId then
            for k = i + 1, #snap do
                if snap[k].id == wantId then
                    return { si = k, di = i, what = "sort" }
                end
            end
        end
    end
    return nil
end

-- Returns a batch of moves on different slots, planned ahead from one read of the slots, or "wait", or nil when finished.
local function SortNext(j)
    local snaps, uncached = {}, false
    for g, group in ipairs(j.groups) do
        snaps[g] = Snapshot(group)
        if snaps[g].uncached then uncached = true end
    end
    if uncached and j.age < INFO_TIMEOUT then
        return "wait"
    end
    local actions = {}
    for _, snap in ipairs(snaps) do
        local used = {}
        while #actions < j.batch do
            local a = PlanSort(snap)
            if not a or used[a.si] or used[a.di] then break end
            used[a.si], used[a.di] = true, true
            table.insert(actions, { src = snap[a.si].slot, dst = snap[a.di].slot, count = a.count, what = a.what })
            Simulate(snap, a.si, snap, a.di, a.n)
        end
    end
    if #actions == 0 then return nil end
    return actions
end

-- Next transfer: a matching partial stack in dst is topped off first, then the first empty dst slot that accepts the item. Slots already used by this batch are left for the next one; a stack whose partial stack in dst is busy waits for it instead of taking an empty slot, so stacks still merge.
local function PlanTransfer(j, src, dst, usedS, usedD)
    for si, e in ipairs(src) do
        local key = SlotName(e.slot)
        if e.id and not usedS[si] and not j.skip[key] and (not j.filter or j.filter[e.id]) then
            if j.toGuildBank and GuildBankRefuses(e.slot) then
                j.skip[key] = true
            else
                local maxStack = e.info and e.info.maxStack or 1
                local busyPartial = false
                local target
                for di, d in ipairs(dst) do
                    if d.id == e.id and d.count < maxStack then
                        if usedD[di] then
                            busyPartial = true
                        else
                            local n = math.min(e.count, maxStack - d.count)
                            target = { si = si, di = di, n = n, count = (n < e.count) and n or nil, what = "top off" }
                            break
                        end
                    end
                end
                if not target and not busyPartial then
                    local blocked = false
                    for di, d in ipairs(dst) do
                        if not d.id and CanPut(e.id, e.info, d.slot) then
                            if usedD[di] then
                                blocked = true
                            else
                                target = { si = si, di = di, what = "move" }
                                break
                            end
                        end
                    end
                    if not target and not blocked then
                        j.full = true
                    end
                end
                if target then return target end
            end
        end
    end
    return nil
end

local function TransferNext(j)
    local src = Snapshot(j.src)
    local dst = Snapshot(j.dst)
    if (src.uncached or dst.uncached) and j.age < INFO_TIMEOUT then
        return "wait"
    end
    if j.checkWithdraw and j.checkWithdraw() then
        j.stopReason = "no guild bank withdrawals left today"
        return nil
    end
    local cap = j.batch
    if j.withdrawsLeft then
        local left = j.withdrawsLeft()
        if left and left > 0 and left < cap then cap = left end
    end
    j.full = false
    local actions, usedS, usedD = {}, {}, {}
    while #actions < cap do
        local a = PlanTransfer(j, src, dst, usedS, usedD)
        if not a then break end
        usedS[a.si], usedD[a.di] = true, true
        table.insert(actions, { src = src[a.si].slot, dst = dst[a.di].slot, count = a.count, what = a.what })
        Simulate(src, a.si, dst, a.di, a.n)
    end
    if #actions == 0 then return nil end
    return actions
end

local function IDSet(slots)
    local set = {}
    for _, s in ipairs(slots) do
        local id = SlotRead(s)
        if id then set[id] = true end
    end
    return set
end

---------------------------------------------------------------------------
-- Runner
---------------------------------------------------------------------------

local function Fingerprint(actions)
    local parts = {}
    for _, a in ipairs(actions) do
        local sid, sc = SlotRead(a.src)
        local did, dc = SlotRead(a.dst)
        table.insert(parts, SlotName(a.src) .. "=" .. tostring(sid) .. "x" .. sc .. ">" .. SlotName(a.dst) .. "=" .. tostring(did) .. "x" .. dc)
    end
    return table.concat(parts, ";")
end

local function Finish(msg)
    if job then
        Debug("finished " .. job.name .. " after " .. job.moves .. " moves")
    end
    job = nil
    runner:Hide()
    ClearCursor()
    if msg then
        Print(msg)
    end
end

local function Abort(reason)
    if job then
        Finish(job.name .. " stopped: " .. reason .. ".")
    end
end

local function DoneMessage(j)
    if j.kind == "sort" then
        return "Sorted!"
    end
    local msg = j.name .. ": moved " .. j.moves .. " stack" .. (j.moves == 1 and "" or "s")
    if j.stopReason then
        msg = msg .. "; stopped, " .. j.stopReason
    elseif j.full then
        msg = msg .. "; " .. (j.toInventory and "your bags are" or "the bank is") .. " full"
    end
    local skipped = 0
    for _ in pairs(j.skip) do skipped = skipped + 1 end
    if skipped > 0 then
        msg = msg .. "; skipped " .. skipped .. " stack" .. (skipped == 1 and "" or "s") .. " the " .. (j.toGuildBank and "guild bank" or "bank") .. " would not take"
    end
    return msg .. "."
end

local function AnyLocked(slots)
    for _, s in ipairs(slots) do
        local _, _, locked = SlotRead(s)
        if locked then return true end
    end
    return false
end

-- Whether anything is on the cursor. In 3.3.5a an item picked up from the guild bank does not count for CursorHasItem(), so GetCursorInfo() is checked too.
local function CursorBusy()
    return CursorHasItem() or GetCursorInfo() ~= nil
end

-- One move: pick up (or split) the source, always drop on the target, then clear the cursor whatever happened, so an item never stays in the player's hand. Returns true when the drop took (nothing was left to clear).
local function Execute(a)
    ClearCursor()
    if a.count then
        SlotSplit(a.src, a.count)
    else
        SlotPickup(a.src)
    end
    SlotPickup(a.dst)
    local left = CursorBusy()
    ClearCursor()
    if left then
        Debug("drop did not take at " .. SlotName(a.dst))
    end
    return not left
end

-- Each tick: wait out the minimum step time, a player holding the cursor, and locked slots; then make sure the last batch landed (its slots changed, or they locked and unlocked) before planning the next one from a fresh read of the slots.
local function Tick(self, elapsed)
    if not job then
        self:Hide()
        return
    end
    job.age = job.age + elapsed
    job.wait = job.wait - elapsed
    if job.wait > 0 then
        return
    end
    job.wait = 0

    if CursorBusy() then
        job.cursorTime = job.cursorTime + elapsed
        if job.cursorTime > CURSOR_TIMEOUT then
            Abort("something is on your cursor")
        end
        return
    end
    job.cursorTime = 0

    local p = job.pending
    if AnyLocked(job.slots) then
        if p then p.sawLock = true end
        job.lockTime = job.lockTime + elapsed
        if job.lockTime > LOCK_TIMEOUT then
            Abort("items stayed locked, the server did not answer")
        end
        return
    end
    job.lockTime = 0

    if p then
        p.t = p.t + elapsed
        if Fingerprint(p.actions) ~= p.fp then
            job.fails = 0
        elseif not p.sawLock and p.t < SETTLE then
            return
        else
            job.fails = job.fails + 1
            if job.fails >= MAX_FAILS then
                job.fails = 0
                if job.kind == "sort" then
                    job.pending = nil
                    Abort("the game refused a move at " .. SlotName(p.actions[1].dst))
                    return
                end
                job.skip[SlotName(p.actions[1].src)] = true
            end
        end
        job.pending = nil
    end

    local actions = job.Next(job)
    if actions == nil then
        Finish(DoneMessage(job))
        return
    elseif actions == "wait" then
        return
    end

    local fp = Fingerprint(actions)
    for _, a in ipairs(actions) do
        Debug(a.what .. " " .. SlotName(a.src) .. " > " .. SlotName(a.dst) .. (a.count and (" count " .. a.count) or ""))
        if Execute(a) then
            job.moves = job.moves + 1
        end
    end
    job.pending = { actions = actions, fp = fp, t = 0, sawLock = false }
    job.wait = job.delay
end

runner:SetScript("OnUpdate", Tick)

local function Start(j)
    if job then
        Print(job.name .. " is still running (/ss stop to cancel).")
        return
    end
    j.age, j.wait, j.moves, j.fails = 0, 0, 0, 0
    j.cursorTime, j.lockTime = 0, 0
    j.pending = nil
    j.batch = j.batch or 1
    j.skip = j.skip or {}
    j.slots = j.slots or {}
    job = j
    ClearCursor()
    runner:Show()
    Debug("started " .. j.name)
end

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------

local function BankOpen()
    return BankFrame and BankFrame:IsShown()
end

local function GuildBankOpen()
    return GuildBankFrame and GuildBankFrame:IsShown()
end

local function CurrentTab()
    local tab = GetCurrentGuildBankTab and GetCurrentGuildBankTab()
    if not tab or tab > (GetNumGuildBankTabs() or 0) then
        return nil
    end
    return tab
end

local function AllSlots(groups)
    local list = {}
    for _, g in ipairs(groups) do
        for _, s in ipairs(g) do table.insert(list, s) end
    end
    return list
end

local function SortBags()
    if not Enabled() then return end
    local groups = GroupsOf(InventoryBags())
    Start({ name = "Sort", kind = "sort", groups = groups, slots = AllSlots(groups), Next = SortNext, delay = BAG_DELAY, batch = BAG_BATCH })
end

local function SortBank()
    if not Enabled() then return end
    if BankOpen() then
        local groups = GroupsOf(BankBags())
        Start({ name = "Bank sort", kind = "sort", groups = groups, slots = AllSlots(groups), Next = SortNext, delay = BAG_DELAY, batch = BAG_BATCH })
    elseif GuildBankOpen() then
        local tab = CurrentTab()
        if not tab then
            Print("open a guild bank tab first.")
            return
        end
        if not tabTextKnown[tab] then
            pendingSortTab = tab
            RequestTabText(tab)
            Debug("reading tab " .. tab .. "'s info text before sorting")
            return
        end
        if IsTabSortLocked(tab) then
            Debug("tab " .. tab .. " is locked against sorting")
            return
        end
        local slots = TabSlots(tab)
        Start({ name = "Guild bank sort", kind = "sort", groups = { slots }, slots = slots, Next = SortNext, delay = GBANK_DELAY, batch = GBANK_BATCH })
    else
        Print("open the bank or the guild bank first.")
    end
end

local function WithdrawsLeft(tab)
    return function()
        local _, _, _, _, _, remaining = GetGuildBankTabInfo(tab)
        return remaining == 0
    end
end

-- mode: "dumpall", "dumplike", or "takelike"
local function Transfer(mode)
    if not Enabled() then return end
    local inv = SlotsOf(InventoryBags())
    local other, toGuildBank, label
    local j = { kind = "transfer", Next = TransferNext, batch = XFER_BATCH }
    if BankOpen() then
        other = SlotsOf(BankBags())
        j.delay = BAG_DELAY
        label = "bank"
    elseif GuildBankOpen() then
        local tab = CurrentTab()
        if not tab then
            Print("open a guild bank tab first.")
            return
        end
        other = TabSlots(tab)
        j.delay = GBANK_DELAY
        toGuildBank = true
        label = "guild bank"
        local _, _, _, canDeposit = GetGuildBankTabInfo(tab)
        if mode ~= "takelike" and canDeposit == nil then
            Print("you cannot deposit into this guild bank tab.")
            return
        end
        if mode == "takelike" then
            j.checkWithdraw = WithdrawsLeft(tab)
            j.withdrawsLeft = function()
                local _, _, _, _, _, remaining = GetGuildBankTabInfo(tab)
                return remaining
            end
        end
    else
        Print("open the bank or the guild bank first.")
        return
    end
    if mode == "dumpall" then
        j.name, j.src, j.dst = "Dump All", inv, other
    elseif mode == "dumplike" then
        j.name, j.src, j.dst = "Dump Like", inv, other
        j.filter = IDSet(other)
    else
        j.name, j.src, j.dst = "Take Like", other, inv
        j.filter = IDSet(inv)
        j.toInventory = true
    end
    j.toGuildBank = toGuildBank and not j.toInventory
    j.slots = {}
    for _, s in ipairs(inv) do table.insert(j.slots, s) end
    for _, s in ipairs(other) do table.insert(j.slots, s) end
    Debug(j.name .. " with the " .. label)
    Start(j)
end

---------------------------------------------------------------------------
-- UI
---------------------------------------------------------------------------

-- Dump All sits on the backpack frame and shows only while the bank or the guild bank is open.
UpdateBagDumpButton = function()
    local b = bagDumpButton
    if not b then return end
    local p = b:GetParent()
    if Enabled() and (bankIsOpen or gbankIsOpen) and p and p:IsShown() and p:GetID() == 0 then b:Show() else b:Hide() end
end

local function UpdateGuildSortButton()
    local b = gbankButtons.sort
    if not b then return end
    local tab = CurrentTab()
    local fs = b:GetFontString()
    if tab and IsTabSortLocked(tab) then
        if fs then fs:SetTextColor(0.5, 0.5, 0.5) end
    else
        if fs then fs:SetTextColor(1, 0.82, 0) end
    end
end

local function MakeButton(name, parent, text, width, pos, onClick, tip)
    local b = CreateFrame("Button", name, parent, "UIPanelButtonTemplate")
    b:SetWidth(width)
    b:SetHeight(18)
    b:SetText(text)
    b:ClearAllPoints()
    b:SetPoint("TOPLEFT", parent, "TOPLEFT", pos[1], pos[2])
    b:SetScript("OnClick", onClick)
    if tip then
        b:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetText(tip, nil, nil, nil, nil, true)
            GameTooltip:Show()
        end)
        b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    end
    return b
end

local function MakeCheck(name, parent, pos, bag)
    local c = CreateFrame("CheckButton", name, parent, "SOCDCheckTemplate")
    c.tooltipText = "Include this bag when sorting, dumping, and taking?"
    c:ClearAllPoints()
    c:SetPoint("TOPLEFT", parent, "TOPLEFT", pos[1], pos[2])
    c.bag = bag
    c:SetChecked(IsBagChecked(bag))
    c:SetScript("OnClick", function(self)
        if self.bag then
            SetBagChecked(self.bag, self:GetChecked() and true or false)
        end
    end)
    return c
end

local function ShowAll(on)
    for i = 1, NUM_CONTAINER_FRAMES do
        local f = _G["ContainerFrame" .. i]
        local c = f and f.socdCheck
        if c then
            if on and c.bag and c.bag >= 0 then c:Show() else c:Hide() end
        end
    end
    if bagSortButton then
        if on and bagSortButton:GetParent() and bagSortButton:GetParent():GetID() == 0 then bagSortButton:Show() else bagSortButton:Hide() end
    end
    for _, b in pairs(bankButtons) do
        if on then b:Show() else b:Hide() end
    end
    for _, b in pairs(gbankButtons) do
        if on then b:Show() else b:Hide() end
    end
    UpdateBagDumpButton()
end

-- Container frames are handed out in the order bags are opened, so each frame's checkbox follows the bag it shows now (frame:GetID()).
local function OnContainerGenerated(frame, size, id)
    if not uiBuilt or not frame then return end
    local c = frame.socdCheck
    if c then
        c.bag = id
        c:SetChecked(IsBagChecked(id))
        if Enabled() and id and id >= 0 then c:Show() else c:Hide() end
    end
    if bagSortButton then
        if id == 0 then
            bagSortButton:SetParent(frame)
            bagSortButton:ClearAllPoints()
            bagSortButton:SetPoint("TOPLEFT", frame, "TOPLEFT", POS.bagSort[1], POS.bagSort[2])
            if Enabled() then bagSortButton:Show() else bagSortButton:Hide() end
        elseif bagSortButton:GetParent() == frame then
            bagSortButton:Hide()
        end
    end
    if bagDumpButton then
        if id == 0 then
            bagDumpButton:SetParent(frame)
            bagDumpButton:ClearAllPoints()
            bagDumpButton:SetPoint("TOPLEFT", frame, "TOPLEFT", POS.bagDumpAll[1], POS.bagDumpAll[2])
            UpdateBagDumpButton()
        elseif bagDumpButton:GetParent() == frame then
            bagDumpButton:Hide()
        end
    end
end

local function BuildBagUI()
    if uiBuilt then return end
    uiBuilt = true
    for i = 1, NUM_CONTAINER_FRAMES do
        local f = _G["ContainerFrame" .. i]
        if f then
            f.socdCheck = MakeCheck("ContainerFrame" .. i .. "SortCheck", f, POS.bagCheck, nil)
            f.socdCheck:Hide()
        end
    end
    bagSortButton = MakeButton("ContainerFrame1SortButton", ContainerFrame1, "Sort", 45, POS.bagSort, function() SortBags() end, "Sort and stack the checked bags.")
    bagSortButton:Hide()
    bagDumpButton = MakeButton("ContainerFrame1DumpAllButton", ContainerFrame1, "Dump All", 62, POS.bagDumpAll, function() Transfer("dumpall") end, "Move everything from your checked bags into the open bank (its checked slots and bags) or the open guild bank tab.")
    bagDumpButton:Hide()
    if ContainerFrame_GenerateFrame then
        hooksecurefunc("ContainerFrame_GenerateFrame", OnContainerGenerated)
    end
    for i = 1, NUM_CONTAINER_FRAMES do
        local f = _G["ContainerFrame" .. i]
        if f and f:IsShown() then
            OnContainerGenerated(f, nil, f:GetID())
        end
    end
end

local function BuildBankUI()
    if bankBuilt or not BankFrame then return end
    bankBuilt = true
    bankButtons.check = MakeCheck("BankFrameSortCheck", BankFrame, POS.bankCheck, BANK)
    bankButtons.sort = MakeButton("BankFrameSortButton", BankFrame, "Sort", 45, POS.bankSort, function() SortBank() end, "Sort and stack the checked bank slots and bank bags.")
    bankButtons.dumplike = MakeButton("BankFrameDumpLikeButton", BankFrame, "Dump Like", 75, POS.bankDumpLike, function() Transfer("dumplike") end, "Move items from your checked bags that the bank already holds.")
    bankButtons.takelike = MakeButton("BankFrameTakeLikeButton", BankFrame, "Take Like", 75, POS.bankTakeLike, function() Transfer("takelike") end, "Take every stack from the bank that matches an item in your checked bags.")
    ShowAll(Enabled())
end

local toggleTimer = CreateFrame("Frame")
toggleTimer:Hide()
toggleTimer:SetScript("OnUpdate", function(self, elapsed)
    if not pendingToggle then
        self:Hide()
        return
    end
    pendingToggle.t = pendingToggle.t + (elapsed or 0)
    if pendingToggle.t >= TOGGLE_TIMEOUT then
        Print("the server did not take the change to guild bank tab " .. pendingToggle.tab .. "'s info text, so its sort lock did not change.")
        pendingToggle = nil
        self:Hide()
    end
end)

local function OnTabTextChanged(tab)
    if tab then tabTextKnown[tab] = true end
    UpdateGuildSortButton()
    if pendingToggle and tabTextKnown[pendingToggle.tab] and IsTabSortLocked(pendingToggle.tab) == pendingToggle.on then
        Print("guild bank tab " .. pendingToggle.tab .. (pendingToggle.on and " is locked: nobody's Sushi Sort will sort it (right-click Sort to unlock)." or " is unlocked and can be sorted again."))
        pendingToggle = nil
        toggleTimer:Hide()
    end
    if pendingSortTab and tabTextKnown[pendingSortTab] then
        local t = pendingSortTab
        pendingSortTab = nil
        if t == CurrentTab() and GuildBankOpen() then
            SortBank()
        end
    end
end

local function OnGuildTabShown()
    local tab = CurrentTab()
    UpdateGuildSortButton()
    RequestTabText(tab)
end

local function OnGuildSortClick(self, button)
    local tab = CurrentTab()
    if button == "RightButton" then
        if not tab or not SetGuildBankText then return end
        if not tabTextKnown[tab] then
            RequestTabText(tab)
            Print("reading this tab's lock from the server; right-click Sort again in a moment.")
            return
        end
        local on = not IsTabSortLocked(tab)
        SetGuildBankText(tab, WithMark(TabText(tab), on))
        pendingToggle = { tab = tab, on = on, t = 0 }
        toggleTimer:Show()
        return
    end
    if tab and tabTextKnown[tab] and IsTabSortLocked(tab) then
        return
    end
    SortBank()
end

local function BuildGuildBankUI()
    if gbankBuilt or not GuildBankFrame then return end
    gbankBuilt = true
    gbankButtons.sort = MakeButton("GBankFrameSortButton", GuildBankFrame, "Sort", 45, POS.gbankSort, OnGuildSortClick, "Left-click: sort and stack this tab.\nRight-click: lock or unlock sorting of this tab for the whole guild (grey means locked). The lock is the [nosort] tag at the start of the tab's Info text.")
    gbankButtons.sort:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    gbankButtons.dumplike = MakeButton("GBankFrameDumpLikeButton", GuildBankFrame, "Dump Like", 75, POS.gbankDumpLike, function() Transfer("dumplike") end, "Move items from your checked bags that this tab already holds.")
    gbankButtons.takelike = MakeButton("GBankFrameTakeLikeButton", GuildBankFrame, "Take Like", 75, POS.gbankTakeLike, function() Transfer("takelike") end, "Take every stack from this tab that matches an item in your checked bags.")
    if GuildBankTab_OnClick then
        hooksecurefunc("GuildBankTab_OnClick", OnGuildTabShown)
    end
    GuildBankFrame:HookScript("OnShow", OnGuildTabShown)
    ShowAll(Enabled())
    OnGuildTabShown()
end

---------------------------------------------------------------------------
-- Saved variables, events, options, slash
---------------------------------------------------------------------------

local function InitSaved()
    if type(SOCD) ~= "table" then SOCD = {} end
    if SOCD.IsEnabled == nil then SOCD.IsEnabled = true end
    SOCD.log = nil
    if type(SOCD.bags) ~= "table" then SOCD.bags = {} end
end

function SOCD_MainFrame_OnLoad(self)
    scanTip = CreateFrame("GameTooltip", "SushiSortScanTooltip", nil, "GameTooltipTemplate")
    self:RegisterEvent("ADDON_LOADED")
    self:RegisterEvent("PLAYER_LOGIN")
    self:RegisterEvent("BANKFRAME_OPENED")
    self:RegisterEvent("BANKFRAME_CLOSED")
    self:RegisterEvent("GUILDBANKFRAME_OPENED")
    self:RegisterEvent("GUILDBANKFRAME_CLOSED")
    self:RegisterEvent("GUILDBANKBAGSLOTS_CHANGED")
    self:RegisterEvent("GUILDBANK_UPDATE_TEXT")
end

function SOCD_MainFrame_OnEvent(self, event, arg1)
    if event == "ADDON_LOADED" and arg1 == ADDON then
        InitSaved()
        if InterfaceOptions_AddCategory and SOCD_OptionsPanel then
            InterfaceOptions_AddCategory(SOCD_OptionsPanel)
        end
    elseif event == "PLAYER_LOGIN" then
        InitSaved()
        BuildBagUI()
        BuildBankUI()
        ShowAll(Enabled())
        Print("loaded. /ss for options and commands.")
    elseif event == "BANKFRAME_OPENED" then
        bankIsOpen = true
        BuildBankUI()
        if bankButtons.check then bankButtons.check:SetChecked(IsBagChecked(BANK)) end
        UpdateBagDumpButton()
    elseif event == "GUILDBANKFRAME_OPENED" then
        gbankIsOpen = true
        tabTextKnown = {}
        pendingSortTab = nil
        BuildGuildBankUI()
        OnGuildTabShown()
        UpdateBagDumpButton()
    elseif event == "GUILDBANKBAGSLOTS_CHANGED" then
        UpdateGuildSortButton()
    elseif event == "GUILDBANK_UPDATE_TEXT" then
        OnTabTextChanged(tonumber(arg1) or CurrentTab())
    elseif event == "BANKFRAME_CLOSED" or event == "GUILDBANKFRAME_CLOSED" then
        if event == "BANKFRAME_CLOSED" then bankIsOpen = false else gbankIsOpen = false; pendingSortTab = nil end
        UpdateBagDumpButton()
        if job and job.name ~= "Sort" then
            Abort("the bank closed")
        end
    end
end

function SOCD_OptionsPanel_OnOk(self)
    if not SOCD then return end
    SOCD.IsEnabled = SOCD_OptionsPanel_OCDEnabled:GetChecked() and true or false
    ShowAll(SOCD.IsEnabled)
    if not SOCD.IsEnabled and job then
        Abort("Sushi Sort was turned off")
    end
end

function SOCD_OptionsPanel_OnCancel(self)
    if SOCD then
        SOCD_OptionsPanel_OCDEnabled:SetChecked(SOCD.IsEnabled)
    end
end

function SOCD_OptionsPanel_OnDefault(self)
    if SOCD then
        SOCD.IsEnabled = true
        ShowAll(true)
    end
    SOCD_OptionsPanel_OnCancel()
end

function SOCD_OptionsPanel_OnRefresh(self)
    SOCD_OptionsPanel_OnCancel()
end

function SOCD_OptionsPanel_OnLoad(panel)
    panel.name = "Sushi Sort"
    panel.okay = SOCD_OptionsPanel_OnOk
    panel.cancel = SOCD_OptionsPanel_OnCancel
    panel.default = SOCD_OptionsPanel_OnDefault
    panel.refresh = SOCD_OptionsPanel_OnRefresh
end

function SOCD_SlashCommand(msg)
    local cmd = string.lower(string.match(msg or "", "^%s*(%S*)") or "")
    if cmd == "sort" then
        SortBags()
    elseif cmd == "bank" then
        SortBank()
    elseif cmd == "dumpall" or cmd == "dumplike" or cmd == "takelike" then
        Transfer(cmd)
    elseif cmd == "stop" then
        if job then Finish(job.name .. " cancelled.") else Print("nothing is running.") end
    elseif cmd == "debug" then
        debugOn = not debugOn
        Print("debug " .. (debugOn and "on" or "off") .. " (this session only).")
    elseif cmd == "help" then
        Print("/ss (options), /ss sort, /ss bank (bank or open guild bank tab), /ss dumpall, /ss dumplike, /ss takelike, /ss stop, /ss debug.")
    else
        InterfaceOptionsFrame_OpenToCategory("Sushi Sort")
    end
end

SLASH_SUSHISORT1 = "/ss"
SlashCmdList["SUSHISORT"] = SOCD_SlashCommand

-- Exposed for the workspace tests only; nothing in game reads it.
SushiSort_Test = { SortNext = SortNext, TransferNext = TransferNext, MakeKey = MakeKey, KeyLess = KeyLess, Tick = Tick, Start = Start, Transfer = Transfer, SortBags = SortBags, SortBank = SortBank, GroupsOf = GroupsOf, InventoryBags = InventoryBags, BankBags = BankBags, InitSaved = InitSaved, IsTabSortLocked = IsTabSortLocked, WithMark = WithMark, OnGuildSortClick = OnGuildSortClick, BuildGuildBankUI = BuildGuildBankUI, BuildBagUI = BuildBagUI, BuildBankUI = BuildBankUI, GetJob = function() return job end, Runner = runner, ToggleTimer = toggleTimer, OnGuildTabShown = OnGuildTabShown }
