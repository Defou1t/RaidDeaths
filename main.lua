local api = require("api")

-- Raid Deaths: counts how many times each raid member died, from joining a
-- raid until leaving it, and lists them with the most deaths on top.
-- Raid members are the unit tokens team1..team50; a death is a member's
-- health reaching 0 after it was seen above 0. Finished raids are kept.
local addon = {
    name = "Raid Deaths",
    author = "Ako/Defou1t",
    desc = "Deaths of every raid member per raid.",
    version = "1.0.6"
}

-- Kept at the Addon root, so replacing this folder never loses the records.
local DATA_FILE = "raid_deaths_data.lua"
local PROBE_FILE = "raid_deaths_probe.lua"

local C = {
    POLL_MS = 500,           -- members are read twice a second
    SOLO_POLL_MS = 2000,     -- not in a team: checked every 2 s
    ZERO_READS = 2,          -- 0 health on two reads in a row is a death (no loading blips)
    STALE_HOURS = 3,         -- a saved raid older than this is closed on start
    SAVE_EVERY_MS = 5000,
    MAX_RAIDS = 30,
    MAX_MEMBERS = 50,
    ROWS = 15,
    WIN_W = 380,
    WIN_H = 560,
}

-- Money-free, but File:Write keeps numbers with 6 digits: times are strings.
local state = {
    raids = {},        -- finished raids, newest first
    current = nil,     -- {started, startEpoch, lastSeenEpoch, members = {[name] = deaths}, order = {...}}
    buttonX = 40,
    buttonY = 440,
}

local idSuffix = ""
local ui = {rows = {}}
local seen = {}        -- name -> {alive = bool, zero = reads at 0}
local view = {raid = 0, page = 1}   -- raid 0 = the current one, n = state.raids[n]
local dirty, lastWriteMs, nextPollMs = false, -100000, -100000
local resetArmedMs = -100000

local function log(message)
    pcall(function() api.Log:Info("[Raid Deaths] " .. tostring(message)) end)
end

local function nowMs()
    local ok, value = pcall(function() return api.Time:GetUiMsec() end)
    return ok and tonumber(value) or 0
end

-- Short local time for the list and the epoch (as a string) for ages.
local function now()
    -- TimeToDate gets the raw value, as in Auction Income (1.0.0 passed
    -- tonumber() of it and the date came out as "?").
    local okEpoch, raw = pcall(function() return api.Time:GetLocalTime() end)
    local epoch = okEpoch and tonumber(raw) or 0
    local ok, t = pcall(function() return api.Time:TimeToDate(raw) end)
    if ok and type(t) == "table" then
        return string.format("%02d-%02d %02d:%02d", tonumber(t.month or t.mon) or 0, tonumber(t.day) or 0,
            tonumber(t.hour) or 0, tonumber(t.minute or t.min) or 0), string.format("%.0f", epoch)
    end
    return "?", string.format("%.0f", epoch)
end

-- ============================================================
-- Storage
-- ============================================================

local function writeNow()
    dirty = false
    lastWriteMs = nowMs()
    local ok, err = pcall(api.File.Write, api.File, DATA_FILE, state)
    if not ok then log("Save failed: " .. tostring(err)) end
end

local function load()
    local ok, loaded = pcall(api.File.Read, api.File, DATA_FILE)
    if not ok or type(loaded) ~= "table" then return end
    if type(loaded.raids) == "table" then state.raids = loaded.raids end
    if type(loaded.current) == "table" and type(loaded.current.members) == "table" then state.current = loaded.current end
    for _, key in ipairs({"buttonX", "buttonY", "winX", "winY"}) do
        if tonumber(loaded[key]) then state[key] = tonumber(loaded[key]) end
    end
end

-- ============================================================
-- Counting
-- ============================================================

local refresh

-- The addon sandbox has no global next(): emptiness goes through pairs.
local function hasAny(t)
    for _ in pairs(t) do return true end
    return false
end

local function startRaid()
    local text, epoch = now()
    state.current = {started = text, startEpoch = epoch, lastSeenEpoch = epoch, members = {}, total = 0}
    seen = {}
    dirty = true
    log("In a raid / party: counting deaths.")
end

local function endRaid()
    local raid = state.current
    state.current = nil
    seen = {}
    if raid and hasAny(raid.members) then
        raid.ended = (now())
        table.insert(state.raids, 1, raid)
        while #state.raids > C.MAX_RAIDS do table.remove(state.raids) end
        log("Raid left: " .. tostring(raid.total or 0) .. " deaths saved (Deaths window).")
    end
    -- The finished raid stays on screen until the next one starts.
    if raid and hasAny(raid.members) then
        if view.raid == 0 then view.raid = 1 elseif view.raid > 0 then view.raid = view.raid + 1 end
    end
    view.page = 1
    writeNow()
end

-- What the client really returns, kept for raid_deaths_probe.lua: one line
-- per token whenever its state (not every point of regen) changes, the last
-- PROBE_LINES of them; load-time facts go to "once".
local PROBE_LINES = 120
local probe = {lines = {}, once = {}, last = {}, dirty = false}

local function raw(value)
    return type(value) .. ":" .. tostring(value)
end

-- key: what has to change for a new line (defaults to the line itself).
local function probeNote(token, line, key)
    key = key or line
    if probe.last[token] == key then return end
    probe.last[token] = key
    local target = (token == "load" or token == "date" or token == "unitinfo" or token == "infobyid") and probe.once or probe.lines
    target[#target + 1] = string.format("%.1f", nowMs() / 1000) .. " " .. token .. " " .. line
    while #probe.lines > PROBE_LINES do table.remove(probe.lines, 1) end
    probe.dirty = true
end

-- Health as a band for the probe: nil, zero, 1 (exactly), low (<5%), mid, full.
local function hpBand(hp, maxHp)
    hp, maxHp = tonumber(hp), tonumber(maxHp)
    if not hp or not maxHp then return "nil" end
    if hp <= 0 then return "zero" end
    if hp == 1 then return "one" end
    if maxHp > 0 and hp * 20 < maxHp then return "low" end
    if hp >= maxHp then return "full" end
    return "mid"
end

-- Offline as true or 1 only: a 0 for "online" is true in Lua.
local function isOffline(value)
    return value == true or value == 1
end

-- Reads one token: name, health, max health, offline (nil when nobody).
local function readToken(token)
    local id = api.Unit:GetUnitId(token)
    if not id then probeNote(token, "no id"); return nil end
    local name = api.Unit:UnitName(token)
    if type(name) ~= "string" or name == "" then name = api.Unit:GetUnitNameById(id) end
    local hpRaw, maxRaw = api.Unit:UnitHealth(token), api.Unit:UnitMaxHealth(token)
    local offRaw = api.Unit:UnitIsOffline(token)
    probeNote(token, tostring(name) .. " id=" .. tostring(id) .. " hp=" .. raw(hpRaw) .. " max=" .. raw(maxRaw)
        .. " off=" .. raw(offRaw),
        tostring(name) .. tostring(id) .. hpBand(hpRaw, maxRaw) .. type(hpRaw) .. tostring(offRaw))
    if type(name) ~= "string" or name == "" then return nil end
    return name, tonumber(hpRaw), tonumber(maxRaw), isOffline(offRaw)
end

-- Applies one poll's reading of a member; returns true when the list changed.
local function readMember(raid, name, hp, maxHp, offline)
    local changed = false
    if raid.members[name] == nil then raid.members[name] = 0; changed = true end
    if offline then
        seen[name] = nil
        return changed
    end
    if not hp or not maxHp or maxHp <= 0 then return changed end
    local s = seen[name]
    if not s then s = {zero = 0}; seen[name] = s end
    if hp <= 0 then
        s.zero = s.zero + 1
        -- Only someone seen alive can die: joining dead is not a death.
        if s.alive and s.zero >= C.ZERO_READS then
            s.alive = false
            raid.members[name] = raid.members[name] + 1
            raid.total = (tonumber(raid.total) or 0) + 1
            changed = true
        end
    else
        s.zero = 0
        s.alive = true
    end
    return changed
end

-- Which team tokens answer and what the Team API says about the group.
local lastAnswering = {}   -- "index=id" of the team tokens of the last scan

local function probeTeam()
    local answering = lastAnswering
    local function ask(name)
        local ok, value = pcall(function() return api.Team[name](api.Team) end)
        return name .. "=" .. (ok and raw(value) or "error")
    end
    local okSelf, selfId = pcall(api.Unit.GetUnitId, api.Unit, "player")
    probeNote("team", "player=" .. tostring(okSelf and selfId) .. " tokens={" .. table.concat(answering, ",") .. "} "
        .. ask("IsPartyTeam") .. " " .. ask("IsPartyRaid"))
end

-- What UnitInfo / GetUnitInfoById hold for you, once (a dead flag maybe).
local function probeFields(label, value)
    if type(value) ~= "table" then probeNote(label, raw(value)); return end
    local parts = {}
    for key, v in pairs(value) do
        if #parts < 40 then parts[#parts + 1] = tostring(key) .. "=" .. (type(v) == "table" and "table" or tostring(v)) end
    end
    table.sort(parts)
    probeNote(label, table.concat(parts, " "))
end

-- GetUnitInfoById(you).social: "raid" in a raid (seen in game), whatever the
-- distance to the others.
local function socialTeam(selfId)
    local ok, info = pcall(api.Unit.GetUnitInfoById, api.Unit, selfId)
    local social = ok and type(info) == "table" and info.social
    return social == "raid" or social == "party" or social == "team", social
end

-- In a raid (or party) when any team token answers - yourself included: in
-- a raid you hold a team slot too (team33 in game). Team tokens answer only
-- for members near you, so alone at the edge of a raid only your own slot is
-- left; 1.0.3 took that for "out of the raid" and split raids. The social
-- field backs that up when no slot answers at all.
local function teamTokens()
    local tokens = {}
    local okSelf, selfId = pcall(api.Unit.GetUnitId, api.Unit, "player")
    lastAnswering = {}
    for index = 1, C.MAX_MEMBERS do
        local token = "team" .. index
        local ok, id = pcall(api.Unit.GetUnitId, api.Unit, token)
        if ok and id then
            tokens[#tokens + 1] = token
            lastAnswering[#lastAnswering + 1] = index .. "=" .. tostring(id)
        end
    end
    if not (okSelf and selfId) then return tokens end
    local inTeam, social = socialTeam(selfId)
    lastAnswering[#lastAnswering + 1] = "social=" .. tostring(social)
    if #tokens == 0 and not inTeam then return {} end
    -- Yourself always through "player" too: team tokens may not carry your
    -- health. Readings are merged per name, so two tokens count once.
    tokens[#tokens + 1] = "player"
    return tokens
end

-- Returns how long until the next poll: twice a second in a raid, every
-- 2 s when solo.
local function poll(ms)
    local tokens = teamTokens()
    if #tokens > 0 then
        probeTeam()
        if not state.current then startRaid(); view.raid, view.page = 0, 1 end
        local raid = state.current
        local changed = false
        -- One reading per name: the lowest health any token gave, offline
        -- only when every token says so.
        local readings, order = {}, {}
        for _, token in ipairs(tokens) do
            local ok, name, hp, maxHp, offline = pcall(readToken, token)
            if not ok then
                probeNote(token, "error " .. tostring(name))
            elseif name then
                local r = readings[name]
                if not r then
                    r = {offline = offline}
                    readings[name] = r
                    order[#order + 1] = name
                elseif not offline then
                    r.offline = false
                end
                if hp and maxHp and (not r.hp or hp < r.hp) then r.hp, r.maxHp = hp, maxHp end
            end
        end
        for _, name in ipairs(order) do
            local r = readings[name]
            if readMember(raid, name, r.hp, r.maxHp, r.offline) then changed = true end
        end
        local _, epoch = now()
        raid.lastSeenEpoch = epoch
        if changed then
            dirty = true
            if refresh then refresh() end
        end
        return C.POLL_MS
    end
    -- Outside a team the probe still watches you (a solo death shows what
    -- the client returns) and whether the client calls this a team.
    -- No slot answering never ends a raid (members out of sight, loading
    -- screens, your own death far from the others): only the client's
    -- "you left / were kicked / the raid was disbanded" does.
    pcall(readToken, "player")
    probeTeam()
    return C.SOLO_POLL_MS
end

-- Reasons of TEAM_MEMBERS_CHANGED that mean you are out of the team, as the
-- client's own raid and party frames handle them (x2ui raidframe/party.lua).
local LEFT_REASONS = {leaved_by_self = true, kicked_by_self = true, dismissed = true}

local function onTeamChanged(...)
    local args = {...}
    local reason, value
    for i = 1, 4 do
        if reason == nil and type(args[i]) == "string" then reason = args[i]
        elseif value == nil and type(args[i]) == "table" then value = args[i] end
    end
    local detail = ""
    if value then
        detail = " party=" .. tostring(value.isParty) .. " index=" .. tostring(value.memberIndex)
            .. " name=" .. tostring(value.name or value.memberName)
    end
    probeNote("event", tostring(reason) .. detail, tostring(nowMs()))
    if LEFT_REASONS[reason] and state.current then
        endRaid()
        if refresh then refresh() end
    elseif reason == "joined_by_self" and not state.current then
        startRaid()
        view.raid, view.page = 0, 1
        if refresh then refresh() end
    end
end

-- ============================================================
-- Window
-- ============================================================

local function makeLabel(parent, id, text, x, y, width, height, align, size)
    local label = parent:CreateChildWidget("label", id, 0, true)
    label:SetExtent(width, height)
    label:RemoveAllAnchors()
    label:AddAnchor("TOPLEFT", parent, x, y)
    label:SetText(text or "")
    if label.style then
        label.style:SetAlign(align or ALIGN.LEFT)
        label.style:SetFontSize(size or FONT_SIZE.MIDDLE or 16)
        label.style:SetColor(0.08, 0.035, 0.01, 1)
    end
    label:Show(true)
    return label
end

local function makeButton(parent, id, text, x, y, width, height, callback)
    local button = parent:CreateChildWidget("button", id, 0, true)
    if ApplyButtonSkin and BUTTON_BASIC then ApplyButtonSkin(button, BUTTON_BASIC.DEFAULT) end
    button:SetExtent(width, height)
    button:RemoveAllAnchors()
    button:AddAnchor("TOPLEFT", parent, x, y)
    button:SetText(text)
    function button:OnClick()
        local ok, err = pcall(callback)
        if not ok then log("Error: " .. tostring(err)) end
        if dirty then writeNow() end
    end
    button:SetHandler("OnClick", button.OnClick)
    button:Show(true)
    return button
end

local function shownRaid()
    if view.raid == 0 then return state.current end
    return state.raids[view.raid]
end

-- Members sorted: most deaths first, then by name.
local function sortedMembers(raid)
    local list = {}
    for name, deaths in pairs(raid and raid.members or {}) do
        list[#list + 1] = {name = name, deaths = tonumber(deaths) or 0}
    end
    table.sort(list, function(a, b)
        if a.deaths ~= b.deaths then return a.deaths > b.deaths end
        return a.name:lower() < b.name:lower()
    end)
    return list
end

refresh = function()
    if not ui.win or not ui.win:IsVisible() then return end
    local raid = shownRaid()
    local list = sortedMembers(raid)
    local pages = math.max(1, math.ceil(#list / C.ROWS))
    if view.page > pages then view.page = pages end
    local title
    if view.raid == 0 then
        title = raid and ("Current raid since " .. tostring(raid.started)) or "Not in a raid"
    else
        title = "Raid " .. view.raid .. "/" .. #state.raids .. ": " .. tostring(raid.started) .. " - " .. tostring(raid.ended)
    end
    ui.title:SetText(title)
    ui.summary:SetText(raid and (#list .. " members, " .. tostring(raid.total or 0) .. " deaths") or
        (#state.raids > 0 and "Finished raids: Older / Newer" or "Join a raid: counting starts by itself"))
    for row = 1, C.ROWS do
        local entry = list[(view.page - 1) * C.ROWS + row]
        local r = ui.rows[row]
        if entry then
            r.rank:SetText(tostring((view.page - 1) * C.ROWS + row) .. ".")
            r.name:SetText(entry.name)
            r.deaths:SetText(tostring(entry.deaths))
        else
            r.rank:SetText(""); r.name:SetText(""); r.deaths:SetText("")
        end
    end
    ui.page:SetText(view.page .. "/" .. pages)
end

local function createWindow()
    local w = api.Interface:CreateEmptyWindow("raid_deaths_win" .. idSuffix)
    ui.win = w
    w:SetExtent(C.WIN_W, C.WIN_H)
    local paper = w:CreateColorDrawable(0.93, 0.86, 0.69, 0.98, "background")
    paper:AddAnchor("TOPLEFT", w, 0, 0)
    paper:AddAnchor("BOTTOMRIGHT", w, 0, 0)
    makeLabel(w, "rd_heading", "Raid Deaths", 12, 10, C.WIN_W - 24, 30, ALIGN.CENTER, FONT_SIZE.LARGE or 20)
    makeButton(w, "rd_close", "X", C.WIN_W - 34, 7, 27, 27, function() w:Show(false) end)
    w:RemoveAllAnchors()
    if state.winX and state.winY then
        w:AddAnchor("TOPLEFT", "UIParent", state.winX, state.winY)
    else
        local screenW = tonumber(api.Interface:GetScreenWidth()) or 1920
        w:AddAnchor("TOPLEFT", "UIParent", math.floor((screenW - C.WIN_W) / 2), 200)
    end
    local handle = w:CreateChildWidget("emptywidget", "rd_drag", 0, true)
    handle:SetExtent(C.WIN_W - 45, 38)
    handle:AddAnchor("TOPLEFT", w, 0, 0)
    handle:SetHandler("OnDragStart", function()
        w:StartMoving()
        api.Cursor:ClearCursor()
        api.Cursor:SetCursorImage(CURSOR_PATH.MOVE, 0, 0)
    end)
    handle:SetHandler("OnDragStop", function()
        state.winX, state.winY = w:GetEffectiveOffset()
        w:StopMovingOrSizing()
        api.Cursor:ClearCursor()
        writeNow()
    end)
    handle:EnableDrag(true)
    handle:Show(true)

    ui.title = makeLabel(w, "rd_title", "", 16, 44, C.WIN_W - 32, 22, ALIGN.CENTER, 14)
    ui.summary = makeLabel(w, "rd_summary", "", 16, 66, C.WIN_W - 32, 22, ALIGN.CENTER, 14)
    makeLabel(w, "rd_h_rank", "#", 16, 94, 34, 22)
    makeLabel(w, "rd_h_name", "Name", 52, 94, 220, 22)
    makeLabel(w, "rd_h_deaths", "Deaths", C.WIN_W - 96, 94, 80, 22, ALIGN.RIGHT)
    for row = 1, C.ROWS do
        local y = 94 + row * 24
        ui.rows[row] = {
            rank = makeLabel(w, "rd_rank_" .. row, "", 16, y, 34, 22),
            name = makeLabel(w, "rd_name_" .. row, "", 52, y, 220, 22),
            deaths = makeLabel(w, "rd_deaths_" .. row, "", C.WIN_W - 96, y, 80, 22, ALIGN.RIGHT),
        }
    end
    local y = C.WIN_H - 76
    makeButton(w, "rd_prev", "<", 16, y, 40, 26, function() view.page = math.max(1, view.page - 1); refresh() end)
    ui.page = makeLabel(w, "rd_page", "", 60, y + 3, 60, 22, ALIGN.CENTER)
    makeButton(w, "rd_next", ">", 124, y, 40, 26, function() view.page = view.page + 1; refresh() end)
    makeButton(w, "rd_current", "Current", 176, y, 90, 26, function() view.raid, view.page = 0, 1; refresh() end)
    y = C.WIN_H - 42
    -- Older / Newer browse finished raids (1 = the last one).
    makeButton(w, "rd_older", "Older raid", 16, y, 110, 26, function()
        view.raid, view.page = math.min(#state.raids, view.raid + 1), 1; refresh()
    end)
    makeButton(w, "rd_newer", "Newer", 132, y, 80, 26, function()
        view.raid, view.page = math.max(0, view.raid - 1), 1; refresh()
    end)
    -- Two clicks within 5 s: zero the current raid, or delete a finished one.
    makeButton(w, "rd_reset", "Reset", C.WIN_W - 106, y, 90, 26, function()
        local ms = nowMs()
        if ms - resetArmedMs > 5000 then
            resetArmedMs = ms
            ui.summary:SetText(view.raid == 0 and "Click Reset again: zero the current raid"
                or "Click Reset again: delete this raid")
            return
        end
        resetArmedMs = -100000
        if view.raid == 0 then
            if state.current then
                for name in pairs(state.current.members) do state.current.members[name] = 0 end
                state.current.total = 0
            end
        elseif state.raids[view.raid] then
            table.remove(state.raids, view.raid)
            view.raid = math.min(view.raid, #state.raids)
        end
        dirty = true
        refresh()
    end)
    w:Show(false)
end

local function toggleWindow()
    if ui.win:IsVisible() then
        ui.win:Show(false)
    else
        ui.win:Show(true)
        refresh()
    end
end

local function createFloatingButton()
    local frame = api.Interface:CreateEmptyWindow("raid_deaths_floating" .. idSuffix, "UIParent")
    ui.floating = frame
    frame:SetExtent(110, 40)
    frame:RemoveAllAnchors()
    frame:AddAnchor("TOPLEFT", "UIParent", state.buttonX, state.buttonY)
    local background = frame:CreateNinePartDrawable(TEXTURE_PATH.HUD, "background")
    background:SetTextureInfo("bg_quest")
    background:SetColor(0, 0, 0, 0.6)
    background:AddAnchor("TOPLEFT", frame, 0, 0)
    background:AddAnchor("BOTTOMRIGHT", frame, 0, 0)
    local button = api.Interface:CreateWidget("button", "raid_deaths_button" .. idSuffix, frame)
    api.Interface:ApplyButtonSkin(button, BUTTON_BASIC.DEFAULT)
    button:SetExtent(100, 28)
    button:AddAnchor("TOPLEFT", frame, 5, 6)
    button:SetText("Deaths")
    button:SetHandler("OnClick", function()
        local ok, err = pcall(toggleWindow)
        if not ok then log("Error: " .. tostring(err)) end
    end)
    button:Show(true)
    frame:SetHandler("OnDragStart", function()
        if api.Input:IsShiftKeyDown() then
            frame:StartMoving()
            api.Cursor:ClearCursor()
            api.Cursor:SetCursorImage(CURSOR_PATH.MOVE, 0, 0)
        end
    end)
    frame:SetHandler("OnDragStop", function()
        state.buttonX, state.buttonY = frame:GetEffectiveOffset()
        frame:StopMovingOrSizing()
        api.Cursor:ClearCursor()
        writeNow()
    end)
    frame:EnableDrag(true)
    frame:Show(true)
end

-- ============================================================
-- Lifecycle
-- ============================================================

local function OnUpdate()
    local ms = nowMs()
    if ms >= nextPollMs then
        local ok, wait = pcall(poll, ms)
        if not ok then log("Count error: " .. tostring(wait)) end
        nextPollMs = ms + (ok and wait or C.SOLO_POLL_MS)
    end
    if dirty and ms - lastWriteMs >= C.SAVE_EVERY_MS then writeNow() end
    if probe.dirty and ms - (probe.writtenMs or -100000) >= C.SAVE_EVERY_MS then
        probe.dirty, probe.writtenMs = false, ms
        pcall(api.File.Write, api.File, PROBE_FILE, {once = probe.once, lines = probe.lines, chat = probe.chat})
    end
end

local function OnLoad()
    -- Windows of a previous load survive an addon reload; new names avoid clashes.
    idSuffix = "_" .. string.format("%.0f", nowMs())
    local ok, err = pcall(load)
    if not ok then log("Load failed: " .. tostring(err)) end
    -- A raid saved long ago (the game was closed in it) is finished now.
    local current = state.current
    local _, epoch = now()
    if current and (tonumber(epoch) or 0) - (tonumber(current.lastSeenEpoch) or 0) > C.STALE_HOURS * 3600 then
        endRaid()
    end
    pcall(function()
        local rawTime = api.Time:GetLocalTime()
        local okDate, date = pcall(function() return api.Time:TimeToDate(rawTime) end)
        probeNote("load", "1.0.5 time=" .. raw(rawTime) .. " date=" .. (okDate and raw(date) or "error " .. tostring(date)))
        if okDate then probeFields("date", date) end
    end)
    pcall(function() probeFields("unitinfo", api.Unit:UnitInfo("player")) end)
    pcall(function() probeFields("infobyid", api.Unit:GetUnitInfoById(api.Unit:GetUnitId("player"))) end)
    ok, err = pcall(createWindow)
    if not ok then log("Window failed: " .. tostring(err)) end
    api:DoIn(200, function()
        local success, buttonErr = pcall(createFloatingButton)
        if not success then log("Button failed: " .. tostring(buttonErr)) end
    end)
    api.On("UPDATE", OnUpdate)
    api.On("TEAM_MEMBERS_CHANGED", function(...)
        local okEvent, eventErr = pcall(onTeamChanged, ...)
        if not okEvent then log("Team event error: " .. tostring(eventErr)) end
    end)
    -- Probe: does "X died." reach addons as a chat message, and in what shape?
    api.On("CHAT_MESSAGE", function(...)
        pcall(function(...)
            local args, hit = {...}, false
            for i = 1, 10 do
                if type(args[i]) == "string" and args[i]:find("died") then hit = true end
            end
            if not hit then return end
            local parts = {}
            for i = 1, 10 do parts[#parts + 1] = raw(args[i]) end
            probe.chat = probe.chat or {}
            probe.chat[#probe.chat + 1] = string.format("%.1f", nowMs() / 1000) .. " " .. table.concat(parts, " | ")
            while #probe.chat > 30 do table.remove(probe.chat, 1) end
            probe.dirty = true
        end, ...)
    end)
    log("1.0.5 loaded. 'Deaths' button opens the list; Shift-drag moves it.")
end

local function OnUnload()
    api.On("UPDATE", function() end)
    api.On("TEAM_MEMBERS_CHANGED", function() end)
    api.On("CHAT_MESSAGE", function() end)
    if ui.win then ui.win:Show(false) end
    if ui.floating then ui.floating:Show(false) end
    writeNow()
end

addon.OnLoad = OnLoad
addon.OnUnload = OnUnload

return addon
