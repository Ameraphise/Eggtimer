addon.name    = 'eggtimer'
addon.author  = 'you'
addon.version = '0.19.1'
addon.desc    = 'Eggtimer: respawn timers for defeated mobs, placeholders and NMs.'
addon.link    = ''

require('common')
local imgui = require('imgui')

-- Optional built-in windows (see ph_data.lua). Your own timers override these.
local ph_data = require('ph_data')

-- Lowercased copy of ph_data, so keys match whatever capitalisation you typed.
local ph_index = {}
local function build_ph_index()
    ph_index = {}
    for key, value in pairs(ph_data) do
        if type(key) == 'string' then
            ph_index[key:lower()] = value
        end
    end
end
build_ph_index()

--------------------------------------------------------------------------------
-- Settings
--------------------------------------------------------------------------------

local DEFEAT_MESSAGES = { [6] = true, [646] = true }

local DEDUPE_SECONDS  = 3
local PAST_DUE_SECONDS = 180      -- a finished (past due) timer stays on screen this long
local MIN_WINDOW_SPAN = 30
local MAX_ROWS        = 30
local NM_KEEP_AFTER_DUE = 7200   -- seconds an NM row stays after its window closes
local CANDIDATE_SECONDS = 15     -- NM mode: how long an unmarked kill waits for you to act
local HDR_BTN_W = 128            -- fallback width of the big buttons (normally sized from their text)
local ROW_BTN_W = 72             -- fallback width of the row buttons (normally sized from their text)
local CONDENSED_K = 0.92         -- condensed mode text size, as a fraction of your Scale setting

-- Saved between sessions.
local cfg = {
    default_respawn = 300,    -- seconds, used when a monster has no timer of its own
    only_known      = false,  -- true = only track monsters that have a timer set
    flash           = true,   -- flash the bar near the end of a timer
    warn_seconds    = 30,     -- how many seconds before the end the flashing starts
    sound           = true,   -- play a ding when a timer finishes
    farm            = false,  -- farm mode: delete a timer shortly after it is due
    scale           = 1.0,    -- window scale (text, buttons and bars)
    nm_mode         = false,  -- NM mode: only placeholders get timers; other kills can be marked or hidden
    nm_default      = 5400,   -- default NM respawn minimum in seconds (1:30:00)
    nm_window       = 600,    -- how long an NM stays "DUE" after its minimum passes
    condensed       = false,  -- condensed mode: no buttons, one slim line per timer
    chat            = true,   -- print the addon's automatic status messages to chat
    show_controls   = true,   -- false = hide every button above the timers (the target stays)
    hover_buttons   = true,   -- timer-row buttons only appear while the mouse is over that timer
    nm_chance       = 15,     -- percent chance that a placeholder kill spawns its NM
    prechime        = true,   -- chime before a known placeholder's timer ends
    debug           = false,  -- runtime only: false | 'defeat' | 'all'
}
local user_timers = {}        -- [lowercase name] = seconds (saved)
local placeholders = {}       -- [server id] = { name = '...', zone = '...' }  (saved)
local ignored      = {}       -- [server id] = true  (saved) mobs hidden for good in NM mode
local nms          = {}       -- [server id] = { name = '...', zone = '...' }  (saved) notorious monsters
local nm_timers    = {}       -- [lowercase name] = seconds (saved) respawn minimum for each NM

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------

local timers  = {}
local recent  = {}
local visible = { true }
local editing = nil           -- { kind = 'default'|'name', name = string, buf = {''}, err = string, focus = true }
local next_key = 0
local nm_cleared = {}         -- [id] = { name, zone, killed }  runtime only: hidden by the Clear button
local hidden_info = {}        -- [id] = { name, zone, killed }  runtime only: hidden by the Hide button
local seen         = {}       -- [lowercase name] = { [server id] = zone }  runtime: ids seen this session
local seen_total   = 0
local last_target_id = nil
local custom       = nil      -- state of the Add custom form, or nil when closed
local custom_counter = 0
local in_command   = false    -- true while a /egg command runs (its replies always print)
local ph_kills     = {}       -- [server id] = kills of a marked placeholder this session (not saved)
local ph_last      = {}       -- [server id] = kill time already counted for ph_kills
local nm_kills     = {}       -- [server id] = total kills of an NM, all sessions (saved)
local nm_last      = {}       -- [server id] = kill time already counted for nm_kills
local hover_until  = {}       -- [row key] = os.clock() time until which that row's buttons stay shown
local ph_group     = {}       -- [placeholder id] = group number (saved): linked placeholders share one kill count
local next_group   = 1
local link_panel   = nil      -- the Link box: { src = placeholder id, buf, sel, err, note } or nil when closed
local seen_names   = {}       -- [lowercase name] = name as the game spells it (for looking up an id's name)
local last_hover_gc = 0

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------

local function say(msg)
    if not cfg.chat and not in_command then
        return
    end
    print(string.format('[eggtimer] %s', msg))
end

local function fmt(seconds)
    seconds = math.max(0, math.floor(seconds))
    local h = math.floor(seconds / 3600)
    local m = math.floor((seconds % 3600) / 60)
    local s = seconds % 60
    if h > 0 then
        return string.format('%d:%02d:%02d', h, m, s)
    end
    return string.format('%d:%02d', m, s)
end

-- Text form that parse_time() accepts, used to pre-fill the edit box.
local function to_input(seconds)
    seconds = math.floor(seconds)
    local h = math.floor(seconds / 3600)
    local m = math.floor((seconds % 3600) / 60)
    local s = seconds % 60
    local out = ''
    if h > 0 then out = out .. h .. 'h' end
    if m > 0 then out = out .. m .. 'm' end
    if s > 0 or out == '' then out = out .. s .. 's' end
    return out
end

-- Accepts: 15 (minutes), 15m, 90s, 1h30m, 10:00 (mm:ss), 1:30:00 (h:mm:ss).
-- Returns seconds, or nil if it can't be read.
local function parse_time(text)
    if text == nil then return nil end
    local str = text:lower():gsub('%s+', '')
    if str == '' then return nil end

    if str:find(':') then
        local parts = {}
        for piece in str:gmatch('[^:]+') do
            local n = tonumber(piece)
            if n == nil then return nil end
            table.insert(parts, n)
        end
        if #parts == 2 then return math.floor(parts[1] * 60 + parts[2]) end
        if #parts == 3 then return math.floor(parts[1] * 3600 + parts[2] * 60 + parts[3]) end
        return nil
    end

    local mult  = { h = 3600, m = 60, s = 1 }
    local total, matched = 0, false
    for num, unit in str:gmatch('(%d+%.?%d*)([hms])') do
        total   = total + tonumber(num) * mult[unit]
        matched = true
    end
    if matched then
        local leftover = str:gsub('%d+%.?%d*[hms]', '')
        if leftover ~= '' then return nil end
        return math.floor(total)
    end

    local n = tonumber(str)
    if n ~= nil then return math.floor(n * 60) end   -- bare number = minutes
    return nil
end

local function current_zone_name()
    local zone_id = AshitaCore:GetMemoryManager():GetParty():GetMemberZone(0)
    return AshitaCore:GetResourceManager():GetString('zones.names', zone_id) or '?'
end

-- Returns { name, id, index } for the player's current target, or nil.
local function get_current_target()
    local target = AshitaCore:GetMemoryManager():GetTarget()
    if target == nil then
        return nil
    end
    local index = target:GetTargetIndex(0)
    if index == nil or index <= 0 then
        return nil
    end
    local entity = AshitaCore:GetMemoryManager():GetEntity()
    local name = entity:GetName(index)
    local id   = entity:GetServerId(index)
    if name == nil or name == '' or id == nil or id == 0 then
        return nil
    end
    return { name = name, id = id, index = index }
end

-- Remember which server ids go with which mob names (kills and targets).
local function remember(name, id, zone)
    if id == nil or id <= 0 then
        return
    end
    local lname = name:lower()
    local entry = seen[lname]
    if entry == nil then
        entry = {}
        seen[lname] = entry
    end
    seen_names[lname] = name
    if entry[id] == nil then
        if seen_total > 3000 then            -- keep memory use bounded
            seen, seen_names, seen_total = {}, {}, 0
            entry = {}
            seen[lname] = entry
            seen_names[lname] = name
        end
        entry[id] = zone
        seen_total = seen_total + 1
    end
end

-- Every id we know for a name: seen this session, plus saved placeholders and NMs.
local function known_ids(name)
    local lname = name:lower()
    local out, have = {}, {}

    local function add(id, zone)
        if not have[id] then
            have[id] = true
            table.insert(out, { id = id, zone = zone or '?' })
        end
    end

    if seen[lname] ~= nil then
        for id, zone in pairs(seen[lname]) do add(id, zone) end
    end
    for id, ph in pairs(placeholders) do
        if ph.name:lower() == lname then add(id, ph.zone) end
    end
    for id, nm in pairs(nms) do
        if nm.name:lower() == lname then add(id, nm.zone) end
    end

    table.sort(out, function (a, b) return a.id < b.id end)
    return out
end

-- Chance (0..1) that at least one of `kills` placeholder kills has spawned the NM,
-- if each kill is an independent chance of cfg.nm_chance percent.
local function spawn_odds(kills)
    local p = cfg.nm_chance / 100
    return 1 - (1 - p) ^ kills
end

local function odds_text(kills)
    local pct = spawn_odds(kills) * 100
    if pct >= 99.5 then
        return '>99%'
    end
    return string.format('%.0f%%', pct)
end

-- An NM was killed: the placeholders in its zone start a fresh run of kills.
local function reset_ph_cycle(zone)
    for id, ph in pairs(placeholders) do
        if ph.zone == zone then
            ph_kills[id] = nil
            ph_last[id]  = nil
        end
    end
end

-- Count a kill for marked placeholders (this session) and NMs (all time).
local function record_kill(id, killed)
    if placeholders[id] ~= nil then
        ph_kills[id] = (ph_kills[id] or 0) + 1
        ph_last[id]  = killed
    end
    if nms[id] ~= nil then
        nm_kills[id] = (nm_kills[id] or 0) + 1
        nm_last[id]  = killed
        reset_ph_cycle(nms[id].zone)
    end
end

-- The name and zone of a mob id we have seen this session (nil if unknown).
local function name_for_id(id)
    for lname, ids in pairs(seen) do
        if ids[id] ~= nil then
            return seen_names[lname] or lname, ids[id]
        end
    end
    return nil, nil
end

--------------------------------------------------------------------------------
-- Saving and loading
--------------------------------------------------------------------------------

local function config_paths()
    local dir = string.format('%s\\config\\addons\\eggtimer\\', AshitaCore:GetInstallPath())
    return dir, dir .. 'settings.lua'
end

local function save_config()
    local dir, file = config_paths()
    ashita.fs.create_dir(dir)

    local f = io.open(file, 'w+')
    if f == nil then
        say('Could not save settings.')
        return
    end
    f:write('return {\n')
    f:write(string.format('    default_respawn = %d,\n', math.floor(cfg.default_respawn)))
    f:write(string.format('    only_known = %s,\n', tostring(cfg.only_known)))
    f:write(string.format('    flash = %s,\n', tostring(cfg.flash)))
    f:write(string.format('    warn_seconds = %d,\n', math.floor(cfg.warn_seconds)))
    f:write(string.format('    sound = %s,\n', tostring(cfg.sound)))
    f:write(string.format('    farm = %s,\n', tostring(cfg.farm)))
    f:write(string.format('    condensed = %s,\n', tostring(cfg.condensed)))
    f:write(string.format('    chat = %s,\n', tostring(cfg.chat)))
    f:write(string.format('    show_controls = %s,\n', tostring(cfg.show_controls)))
    f:write(string.format('    hover_buttons = %s,\n', tostring(cfg.hover_buttons)))
    f:write(string.format('    nm_chance = %s,\n', tostring(cfg.nm_chance)))
    f:write(string.format('    prechime = %s,\n', tostring(cfg.prechime)))
    f:write(string.format('    scale = %.2f,\n', cfg.scale))
    f:write(string.format('    nm_mode = %s,\n', tostring(cfg.nm_mode)))
    f:write(string.format('    nm_default = %d,\n', math.floor(cfg.nm_default)))
    f:write(string.format('    nm_window = %d,\n', math.floor(cfg.nm_window)))
    f:write('    placeholders = {\n')
    for id, ph in pairs(placeholders) do
        f:write(string.format('        [%d] = { name = %q, zone = %q },\n', id, ph.name, ph.zone))
    end
    f:write('    },\n')
    f:write('    ignored = {\n')
    for id in pairs(ignored) do
        f:write(string.format('        [%d] = true,\n', id))
    end
    f:write('    },\n')
    f:write('    ph_links = {\n')
    for id, group in pairs(ph_group) do
        f:write(string.format('        [%d] = %d,\n', id, group))
    end
    f:write('    },\n')
    f:write('    nm_kills = {\n')
    for id, n in pairs(nm_kills) do
        f:write(string.format('        [%d] = %d,\n', id, n))
    end
    f:write('    },\n')
    f:write('    nms = {\n')
    for id, nm in pairs(nms) do
        f:write(string.format('        [%d] = { name = %q, zone = %q },\n', id, nm.name, nm.zone))
    end
    f:write('    },\n')
    f:write('    nm_timers = {\n')
    for name, secs in pairs(nm_timers) do
        f:write(string.format('        [%q] = %d,\n', name, math.floor(secs)))
    end
    f:write('    },\n')
    -- NM timers are long, so keep the running ones across relogs and reloads.
    f:write('    nm_rows = {\n')
    for _, t in ipairs(timers) do
        if t.nm_row then
            f:write(string.format(
                '        { id = %d, name = %q, zone = %q, killed = %d, min = %d, max = %d, source = %q },\n',
                t.id, t.name, t.zone, t.killed, t.min, t.max, t.source))
        end
    end
    f:write('    },\n')
    f:write('    timers = {\n')
    for name, secs in pairs(user_timers) do
        f:write(string.format('        [%q] = %d,\n', name, math.floor(secs)))
    end
    f:write('    },\n}\n')
    f:close()
end

local settings_migrated = false

local function load_config()
    local _, file = config_paths()
    local chunk = loadfile(file)
    if chunk == nil then
        -- First run as Eggtimer: carry over the settings saved under the old name (nmtimer).
        local old = string.format('%s\\config\\addons\\nmtimer\\settings.lua', AshitaCore:GetInstallPath())
        chunk = loadfile(old)
        settings_migrated = (chunk ~= nil)
    end
    if chunk == nil then
        return
    end
    local ok, data = pcall(chunk)
    if not ok or type(data) ~= 'table' then
        return
    end
    if type(data.default_respawn) == 'number' then cfg.default_respawn = data.default_respawn end
    if type(data.only_known) == 'boolean' then cfg.only_known = data.only_known end
    if type(data.flash) == 'boolean' then cfg.flash = data.flash end
    if type(data.warn_seconds) == 'number' then cfg.warn_seconds = data.warn_seconds end
    if type(data.sound) == 'boolean' then cfg.sound = data.sound end
    if type(data.farm) == 'boolean' then cfg.farm = data.farm end
    if type(data.condensed) == 'boolean' then cfg.condensed = data.condensed end
    if type(data.chat) == 'boolean' then cfg.chat = data.chat end
    if type(data.show_controls) == 'boolean' then cfg.show_controls = data.show_controls end
    if type(data.hover_buttons) == 'boolean' then cfg.hover_buttons = data.hover_buttons end
    if type(data.nm_chance) == 'number' then cfg.nm_chance = math.max(0.1, math.min(100, data.nm_chance)) end
    if type(data.prechime) == 'boolean' then cfg.prechime = data.prechime end
    if type(data.scale) == 'number' then cfg.scale = math.max(0.6, math.min(2.5, data.scale)) end
    if type(data.nm_mode) == 'boolean' then cfg.nm_mode = data.nm_mode end
    if type(data.nm_default) == 'number' then cfg.nm_default = data.nm_default end
    if type(data.nm_window) == 'number' then cfg.nm_window = data.nm_window end
    if type(data.timers) == 'table' then
        for name, secs in pairs(data.timers) do
            if type(name) == 'string' and type(secs) == 'number' then
                user_timers[name] = secs
            end
        end
    end
    if type(data.placeholders) == 'table' then
        for id, ph in pairs(data.placeholders) do
            if type(id) == 'number' and type(ph) == 'table' and type(ph.name) == 'string' then
                placeholders[id] = { name = ph.name, zone = tostring(ph.zone or '?') }
            end
        end
    end
    if type(data.ignored) == 'table' then
        for id, flag in pairs(data.ignored) do
            if type(id) == 'number' and flag == true then
                ignored[id] = true
            end
        end
    end
    if type(data.ph_links) == 'table' then
        for id, group in pairs(data.ph_links) do
            if type(id) == 'number' and type(group) == 'number' then
                ph_group[id] = math.floor(group)
                if ph_group[id] >= next_group then
                    next_group = ph_group[id] + 1
                end
            end
        end
    end
    if type(data.nm_kills) == 'table' then
        for id, n in pairs(data.nm_kills) do
            if type(id) == 'number' and type(n) == 'number' then
                nm_kills[id] = math.floor(n)
            end
        end
    end
    if type(data.nms) == 'table' then
        for id, nm in pairs(data.nms) do
            if type(id) == 'number' and type(nm) == 'table' and type(nm.name) == 'string' then
                nms[id] = { name = nm.name, zone = tostring(nm.zone or '?') }
            end
        end
    end
    if type(data.nm_timers) == 'table' then
        for name, secs in pairs(data.nm_timers) do
            if type(name) == 'string' and type(secs) == 'number' then
                nm_timers[name] = secs
            end
        end
    end
    if type(data.nm_rows) == 'table' then
        local now = os.time()
        for _, r in ipairs(data.nm_rows) do
            if type(r) == 'table' and type(r.id) == 'number' and type(r.name) == 'string'
               and type(r.killed) == 'number' and type(r.min) == 'number' and type(r.max) == 'number'
               and (now - r.killed) <= (r.max + NM_KEEP_AFTER_DUE) then
                next_key = next_key + 1
                table.insert(timers, {
                    key = next_key, id = r.id, name = r.name, zone = tostring(r.zone or '?'),
                    killed = r.killed, min = r.min, max = r.max,
                    source = r.source or 'nm', nm_row = true, custom = (r.source == 'custom') or nil,
                    announced = (now - r.killed) >= r.min,    -- no ding for timers that ended while away
                })
            end
        end
    end
end

--------------------------------------------------------------------------------
-- Scale
--------------------------------------------------------------------------------

local scale_warned = false

-- Applies text scaling to the current window. Returns true if a font was pushed
-- (the caller must then call imgui.PopFont() before imgui.End()).
-- Ashita 4.30+ removed SetWindowFontScale, so try that first for older clients
-- and fall back to PushFont with a size on newer ones.
local function apply_text_scale(scale)
    if imgui.SetWindowFontScale ~= nil then
        imgui.SetWindowFontScale(scale)
        return false
    end

    local base = (imgui.GetFontSize ~= nil) and imgui.GetFontSize() or 14
    local ok = pcall(imgui.PushFont, nil, base * scale)
    if ok then
        return true
    end

    if not scale_warned then
        scale_warned = true
        say('Text scaling is not supported by this Ashita version; only the bar width will scale.')
    end
    return false
end

local function set_scale(value)
    value = math.max(0.6, math.min(2.5, value))
    cfg.scale = math.floor(value * 20 + 0.5) / 20      -- round to 0.05
    save_config()
end

--------------------------------------------------------------------------------
-- Sound
--------------------------------------------------------------------------------

local function play_warn()
    if not cfg.sound or not cfg.prechime then
        return
    end
    local ok, err = pcall(ashita.misc.play_sound, addon.path .. 'warn.wav')
    if not ok then
        say('Could not play warn.wav: ' .. tostring(err))
    end
end

local function play_ding()
    if not cfg.sound then
        return
    end
    local file = addon.path .. 'ding.wav'
    local ok, err = pcall(ashita.misc.play_sound, file)
    if not ok then
        say('Could not play ding.wav: ' .. tostring(err))
    end
end

--------------------------------------------------------------------------------
-- Timer rows
--------------------------------------------------------------------------------

local function lookup(name, zone)
    local row = ph_index[name:lower()]
    if row == nil then
        return {}
    end
    local entries = (row.nm ~= nil) and { row } or row
    local matches = {}
    for _, entry in ipairs(entries) do
        if entry.zone == nil or entry.zone:lower() == zone:lower() then
            table.insert(matches, entry)
        end
    end
    return matches
end

local function make_row(id, name, zone, nm, min, max, source, killed)
    if max <= min then
        max = min + MIN_WINDOW_SPAN
    end
    next_key = next_key + 1
    return {
        key = next_key, id = id, name = name, zone = zone, nm = nm,
        killed = killed or os.time(), min = min, max = max,
        source = source,                 -- 'yours' | 'data' | 'default'
        announced = false,
    }
end

-- A kill in NM mode that has not been marked as a placeholder yet: no timer,
-- just buttons to mark it (PH) or hide it for good.
local function make_candidate(id, name, zone, killed)
    next_key = next_key + 1
    return {
        key = next_key, id = id, name = name, zone = zone,
        killed = killed or os.time(), min = 0, max = 0,
        candidate = true, source = 'candidate', announced = true,
        born = os.clock(),                    -- starts the 15-second countdown
    }
end

-- Timer row(s) for a kill (empty if there is nothing to track).
local function timer_rows(id, name, zone, killed)
    local lname = name:lower()
    local rows = {}

    -- A marked NM always gets its own long timer, shown on the NMs tab.
    if nms[id] ~= nil then
        local secs = nm_timers[lname] or cfg.nm_default
        local row  = make_row(id, name, zone, nil, secs, secs + cfg.nm_window,
                              nm_timers[lname] and 'nm' or 'nmdefault', killed)
        row.nm_row = true
        table.insert(rows, row)
        return rows
    end

    local entries = lookup(name, zone)

    if user_timers[lname] ~= nil then
        local s = user_timers[lname]
        table.insert(rows, make_row(id, name, zone, nil, s, s, 'yours', killed))
    elseif #entries > 0 then
        for _, entry in ipairs(entries) do
            table.insert(rows, make_row(id, name, zone, entry.nm, entry.min, entry.max, 'data', killed))
        end
    elseif (not cfg.only_known) or placeholders[id] ~= nil then
        local s = cfg.default_respawn
        table.insert(rows, make_row(id, name, zone, nil, s, s, 'default', killed))
    end
    return rows
end

local function remove_rows_for(id)
    for i = #timers, 1, -1 do
        if timers[i].id == id then
            table.remove(timers, i)
        end
    end
end

local function add_kill(id, name)
    local zone   = current_zone_name()
    local killed = os.time()

    remove_rows_for(id)

    if nms[id] ~= nil then
        -- Known NM: straight to the NMs tab, whatever the mode.
        for _, row in ipairs(timer_rows(id, name, zone, killed)) do
            table.insert(timers, row)
        end
        save_config()
    elseif cfg.nm_mode and placeholders[id] == nil then
        if ignored[id] or nm_cleared[id] then
            return                                    -- hidden (Hide = for good, Clear = until NM mode is off)
        end
        table.insert(timers, make_candidate(id, name, zone, killed))
    else
        for _, row in ipairs(timer_rows(id, name, zone, killed)) do
            table.insert(timers, row)
        end
    end

    -- Keep the ordinary list short; NM rows are never trimmed.
    local count = 0
    for _, t in ipairs(timers) do
        if not t.nm_row then count = count + 1 end
    end
    local i = 1
    while count > MAX_ROWS and i <= #timers do
        if not timers[i].nm_row then
            table.remove(timers, i)
            count = count - 1
        else
            i = i + 1
        end
    end
end

-- Join two placeholders into one group, so their kills count together.
-- If either already belongs to a group, the groups are merged.
local function link_ids(a, b)
    if a == b then
        return
    end
    local ga, gb = ph_group[a], ph_group[b]
    if ga ~= nil and gb ~= nil then
        if ga ~= gb then
            for id, g in pairs(ph_group) do
                if g == gb then ph_group[id] = ga end
            end
        end
    elseif ga ~= nil then
        ph_group[b] = ga
    elseif gb ~= nil then
        ph_group[a] = gb
    else
        ph_group[a] = next_group
        ph_group[b] = next_group
        next_group  = next_group + 1
    end
    save_config()
end

-- Take one placeholder out of its group (a group left with one member is dissolved).
local function unlink_id(id)
    local g = ph_group[id]
    if g == nil then
        return
    end
    ph_group[id] = nil

    local left, count = nil, 0
    for pid, pg in pairs(ph_group) do
        if pg == g then
            left  = pid
            count = count + 1
        end
    end
    if count == 1 then
        ph_group[left] = nil
    end
    save_config()
end

-- Kills this session for a placeholder: its own, plus those of everything linked to it.
local function combined_kills(id)
    local g = ph_group[id]
    if g == nil then
        return ph_kills[id] or 0
    end
    local total = 0
    for pid, pg in pairs(ph_group) do
        if pg == g then
            total = total + (ph_kills[pid] or 0)
        end
    end
    return total
end

-- A placeholder was just killed. The placeholders linked to it share one NM, so:
--   * their timers that have already ended (due or past due) are cleared, and
--   * their timers that are still counting down are reset to the full time from now.
-- Returns how many were cleared and how many were reset.
local function update_linked_timers(id, now)
    local group = ph_group[id]
    if group == nil then
        return 0, 0
    end

    local cleared, restarted = 0, 0
    for i = #timers, 1, -1 do
        local t = timers[i]
        if t.id ~= id and ph_group[t.id] == group and not t.nm_row and not t.candidate then
            if (now - t.killed) >= t.min then
                table.remove(timers, i)
                cleared = cleared + 1
            else
                t.killed     = now
                t.announced  = false
                t.pre_warned = false
                restarted    = restarted + 1
            end
        end
    end
    return cleared, restarted
end

-- Mark a mob (by server id) as a placeholder.
local function mark_placeholder(id, name, zone, killed)
    if killed ~= nil and ph_last[id] ~= killed then
        ph_kills[id] = (ph_kills[id] or 0) + 1
        ph_last[id]  = killed
    end
    placeholders[id] = { name = name, zone = zone }
    ignored[id] = nil
    if nms[id] ~= nil then
        nms[id] = nil
        remove_rows_for(id)
    end
    save_config()

    -- A waiting candidate row becomes a real timer, counted from the kill time.
    local was_candidate = false
    for i = #timers, 1, -1 do
        if timers[i].id == id and timers[i].candidate then
            table.remove(timers, i)
            was_candidate = true
        end
    end
    if was_candidate then
        for _, row in ipairs(timer_rows(id, name, zone, killed)) do
            table.insert(timers, row)
        end
    end
    say(string.format('%s (id %d) marked as a placeholder.', name, id))
end

local function unmark_placeholder(id)
    local ph = placeholders[id]
    placeholders[id] = nil
    unlink_id(id)
    save_config()

    -- In NM mode an unmarked mob goes back to being a candidate.
    if cfg.nm_mode then
        local name, zone, killed
        for _, t in ipairs(timers) do
            if t.id == id then
                name, zone, killed = t.name, t.zone, t.killed
                break
            end
        end
        remove_rows_for(id)
        if name ~= nil then
            table.insert(timers, make_candidate(id, name, zone, killed))
        end
    end
    say(string.format('%s (id %d) is no longer a placeholder.', ph and ph.name or '?', id))
end

-- Hide a mob for good (NM mode).
local function ignore_mob(id)
    for _, t in ipairs(timers) do
        if t.id == id and not t.nm_row then
            hidden_info[id] = { name = t.name, zone = t.zone, killed = t.killed }
            break
        end
    end
    ignored[id] = true
    nm_cleared[id] = nil
    placeholders[id] = nil
    unlink_id(id)
    nms[id] = nil
    remove_rows_for(id)
    save_config()
end

-- Mark a mob (by server id) as a notorious monster. If a kill time is given, its
-- NM timer starts from then and the row moves to the NMs tab.
local function mark_nm(id, name, zone, killed)
    if killed ~= nil and nm_last[id] ~= killed then
        nm_kills[id] = (nm_kills[id] or 0) + 1
        nm_last[id]  = killed
        reset_ph_cycle(zone)
    end
    nms[id] = { name = name, zone = zone }
    placeholders[id] = nil
    unlink_id(id)
    ignored[id] = nil
    remove_rows_for(id)

    if killed ~= nil then
        for _, row in ipairs(timer_rows(id, name, zone, killed)) do
            table.insert(timers, row)
        end
    end
    save_config()
    say(string.format('%s (id %d) marked as an NM.', name, id))
end

local function unmark_nm(id)
    local nm = nms[id]
    nms[id] = nil

    local name, zone, killed
    for _, t in ipairs(timers) do
        if t.id == id then
            name, zone, killed = t.name, t.zone, t.killed
            break
        end
    end
    remove_rows_for(id)

    if name ~= nil then
        if cfg.nm_mode and placeholders[id] == nil then
            table.insert(timers, make_candidate(id, name, zone, killed))
        else
            for _, row in ipairs(timer_rows(id, name, zone, killed)) do
                table.insert(timers, row)
            end
        end
    end
    save_config()
    say(string.format('%s (id %d) is no longer an NM.', nm and nm.name or '?', id))
end

-- Hide: take this mob off the list for now. In NM mode it stays hidden until NM mode
-- is turned off or you press Restore. Nothing is saved (unlike Ignore).
local function hide_mob(id)
    for _, t in ipairs(timers) do
        if t.id == id and not t.nm_row then
            nm_cleared[id] = { name = t.name, zone = t.zone, killed = t.killed }
            break
        end
    end
    remove_rows_for(id)
end

-- How many mobs are currently hidden (by Hide or by Clear).
local function count_hidden()
    local have, n = {}, 0
    for id in pairs(ignored) do
        have[id] = true
        n = n + 1
    end
    for id in pairs(nm_cleared) do
        if not have[id] then
            n = n + 1
        end
    end
    return n
end

-- Restore every hidden mob.
--   Outside NM mode (farming): their timers come back, and they are un-hidden.
--   In NM mode: only placeholders matter, so the lists are simply emptied and the
--   mobs show again on their next kill.
local function restore_hidden()
    local n = count_hidden()

    if not cfg.nm_mode then
        for _, group in ipairs({ nm_cleared, hidden_info }) do
            for id, info in pairs(group) do
                for _, row in ipairs(timer_rows(id, info.name, info.zone, info.killed)) do
                    table.insert(timers, row)
                end
            end
        end
    end

    ignored     = {}
    nm_cleared  = {}
    hidden_info = {}
    save_config()

    if n == 0 then
        say('Nothing was hidden.')
    elseif cfg.nm_mode then
        say(string.format('%d hidden mob(s) restored. They show again on their next kill.', n))
    else
        say(string.format('%d hidden mob(s) restored, with their timers.', n))
    end
end

-- The Clear button (NM mode): hide every unmarked mob on screen. Nothing is saved;
-- they come back when NM mode is turned off.
local function clear_nm_displayed()
    local n = 0
    for i = #timers, 1, -1 do
        local t = timers[i]
        if t.candidate then
            nm_cleared[t.id] = { name = t.name, zone = t.zone, killed = t.killed }
            table.remove(timers, i)
            n = n + 1
        end
    end
    if n > 0 then
        say(string.format('Cleared %d mob(s). They return when NM mode is turned off.', n))
    end
end

-- Re-sort the current rows when NM mode is switched on or off.
local function apply_nm_mode()
    if cfg.nm_mode then
        local seen, candidates = {}, {}
        for i = #timers, 1, -1 do
            local t = timers[i]
            if not t.candidate and not t.nm_row and placeholders[t.id] == nil then
                if not seen[t.id] and not ignored[t.id] then
                    seen[t.id] = true
                    table.insert(candidates, make_candidate(t.id, t.name, t.zone, t.killed))
                end
                table.remove(timers, i)
            end
        end
        for _, c in ipairs(candidates) do
            table.insert(timers, c)
        end
    else
        local rebuilt = {}
        for i = #timers, 1, -1 do
            local t = timers[i]
            if t.candidate then
                table.remove(timers, i)
                for _, row in ipairs(timer_rows(t.id, t.name, t.zone, t.killed)) do
                    table.insert(rebuilt, row)
                end
            end
        end
        for _, r in ipairs(rebuilt) do
            table.insert(timers, r)
        end

        -- Bring back anything hidden with the Clear button.
        for id, info in pairs(nm_cleared) do
            for _, row in ipairs(timer_rows(id, info.name, info.zone, info.killed)) do
                table.insert(timers, row)
            end
        end
        nm_cleared = {}

        -- ...and the timers of mobs hidden with the Hide button.
        for id, info in pairs(hidden_info) do
            for _, row in ipairs(timer_rows(id, info.name, info.zone, info.killed)) do
                table.insert(timers, row)
            end
        end
        hidden_info = {}
    end
end

local function set_user_timer(name, secs)
    local lname = name:lower()
    user_timers[lname] = secs
    save_config()

    -- Update rows already on screen for this monster.
    for _, t in ipairs(timers) do
        if not t.candidate and not t.nm_row and not t.custom and t.name:lower() == lname then
            t.min       = secs
            t.max       = (secs + MIN_WINDOW_SPAN)
            t.source    = 'yours'
            t.announced = false
            t.pre_warned = false
        end
    end
    say(string.format('%s respawn set to %s (saved).', name, fmt(secs)))
end

local function set_default(secs)
    cfg.default_respawn = secs
    save_config()

    for _, t in ipairs(timers) do
        if t.source == 'default' then
            t.min       = secs
            t.max       = secs + MIN_WINDOW_SPAN
            t.announced = false
            t.pre_warned = false
        end
    end
    say(string.format('Default respawn set to %s (saved).', fmt(secs)))
end

-- Respawn minimum for one NM (by name). The window opens at this time.
local function set_nm_timer(name, secs)
    local lname = name:lower()
    nm_timers[lname] = secs

    for _, t in ipairs(timers) do
        if t.nm_row and not t.custom and t.name:lower() == lname then
            t.min       = secs
            t.max       = secs + cfg.nm_window
            t.source    = 'nm'
            t.announced = false
            t.pre_warned = false
        end
    end
    save_config()
    say(string.format('%s respawn minimum set to %s (saved).', name, fmt(secs)))
end

local function set_nm_default(secs)
    cfg.nm_default = secs

    for _, t in ipairs(timers) do
        if t.nm_row and t.source == 'nmdefault' then
            t.min       = secs
            t.max       = secs + cfg.nm_window
            t.announced = false
            t.pre_warned = false
        end
    end
    save_config()
    say(string.format('Default NM respawn set to %s (saved).', fmt(secs)))
end

-- A one-off timer you create yourself. `id` is optional: with a real server id the
-- row behaves like a kill of that mob; without one it gets a private negative id.
local function add_custom(name, secs, id)
    local zone = current_zone_name()

    if id == nil then
        custom_counter = custom_counter + 1
        id = -custom_counter
    else
        remove_rows_for(id)
        remember(name, id, zone)
    end

    local row = make_row(id, name, zone, nil, secs, secs, 'custom', os.time())
    row.custom = true
    if id > 0 and nms[id] ~= nil then
        row.nm_row = true                     -- a known NM: goes to the NMs tab
    end
    table.insert(timers, row)

    if row.nm_row then
        save_config()
    end
    say(string.format('Custom timer: %s for %s%s.', name, fmt(secs), id > 0 and string.format(' (id %d)', id) or ''))
end

local function set_condensed(value)
    cfg.condensed = value
    editing = nil
    custom  = nil
    save_config()
end

--------------------------------------------------------------------------------
-- Packet handling: detect kills
--------------------------------------------------------------------------------

ashita.events.register('packet_in', 'eggtimer_packet_in', function (e)
    if e.id ~= 0x0029 then
        return
    end

    local target_id    = struct.unpack('I', e.data, 0x08 + 1)
    local target_index = struct.unpack('H', e.data, 0x16 + 1)
    local message      = bit.band(struct.unpack('H', e.data, 0x18 + 1), 0x7FFF)

    if cfg.debug == 'all' then
        say(string.format('0x29 message %d (target index %d)', message, target_index))
    end

    if not DEFEAT_MESSAGES[message] then
        return
    end

    local now = os.time()
    if recent[target_id] ~= nil and (now - recent[target_id]) < DEDUPE_SECONDS then
        return
    end
    recent[target_id] = now

    local name = AshitaCore:GetMemoryManager():GetEntity():GetName(target_index)

    if cfg.debug then
        say(string.format('defeat: message %d, target index %d, name "%s"',
            message, target_index, tostring(name)))
    end

    if name == nil or name == '' then
        return
    end

    remember(name, target_id, current_zone_name())
    record_kill(target_id, now)
    add_kill(target_id, name)

    local cleared, restarted = update_linked_timers(target_id, now)
    if cleared > 0 or restarted > 0 then
        say(string.format('%s killed: %d linked timer(s) cleared, %d reset.', name, cleared, restarted))
    end

    -- /egg debug: say what the link check saw, to help find out why a timer was not cleared.
    if cfg.debug then
        local group = ph_group[target_id]
        local others = 0
        if group ~= nil then
            for _, t in ipairs(timers) do
                if t.id ~= target_id and ph_group[t.id] == group and not t.nm_row and not t.candidate then
                    others = others + 1
                end
            end
        end
        say(string.format('link check: %s id %d | linked group %s | other linked timers on screen: %d | cleared %d, reset %d',
            name, target_id, group and tostring(group) or 'NONE (not linked)', others, cleared, restarted))
    end
end)

--------------------------------------------------------------------------------
-- UI
--------------------------------------------------------------------------------

-- A small button that is green when on and grey when off.
local function toggle_button(label, on)
    local col = on and { 0.12, 0.50, 0.18, 1.0 } or { 0.35, 0.35, 0.35, 1.0 }
    imgui.PushStyleColor(ImGuiCol_Button, col)
    local clicked = imgui.SmallButton(label)
    imgui.PopStyleColor()
    return clicked
end

-- A fixed-width button that is green when on and grey when off.
local function toggle_btn(label, on, width)
    local col = on and { 0.12, 0.50, 0.18, 1.0 } or { 0.35, 0.35, 0.35, 1.0 }
    imgui.PushStyleColor(ImGuiCol_Button, col)
    local clicked = imgui.Button(label, { width, 0 })
    imgui.PopStyleColor()
    return clicked
end

local function begin_edit(kind, name, seconds)
    custom = nil
    link_panel = nil
    editing = { kind = kind, name = name, buf = { to_input(seconds) }, err = nil, focus = true }
end

local function draw_editor()
    local who
    if editing.kind == 'default' then
        who = 'the default timer'
    elseif editing.kind == 'nm_default' then
        who = 'the default NM timer'
    elseif editing.kind == 'nm_name' then
        who = editing.name .. ' (NM)'
    else
        who = editing.name
    end
    imgui.Text(string.format('Respawn time for %s', who))
    imgui.TextDisabled('e.g. 15m   1h30m   90s   10:00   (a plain number = minutes)')

    if editing.focus then
        imgui.SetKeyboardFocusHere()
        editing.focus = false
    end
    local entered = imgui.InputText('##nmt_edit', editing.buf, 32, ImGuiInputTextFlags_EnterReturnsTrue)
    imgui.SameLine()
    local save = imgui.Button('Save')
    imgui.SameLine()
    local cancel = imgui.Button('Cancel')

    if editing.err then
        imgui.TextColored({ 1.0, 0.4, 0.4, 1.0 }, editing.err)
    end

    if cancel then
        editing = nil
    elseif entered or save then
        local secs = parse_time(editing.buf[1])
        if secs == nil or secs <= 0 then
            editing.err = 'Could not read that time.'
        else
            if editing.kind == 'default' then
                set_default(secs)
            elseif editing.kind == 'nm_default' then
                set_nm_default(secs)
            elseif editing.kind == 'nm_name' then
                set_nm_timer(editing.name, secs)
            else
                set_user_timer(editing.name, secs)
            end
            editing = nil
        end
    end
    imgui.Separator()
end

-- Pixel width of a piece of text in the current font (nil if ImGui can't tell us).
local function text_w(text)
    local ok, x = pcall(imgui.CalcTextSize, text)
    if ok then
        if type(x) == 'table' then return x[1] end
        if type(x) == 'number' then return x end
    end
    return nil
end

-- Width for a set of equal buttons: the widest label plus padding, so no text is cut off.
local function fit_width(labels, fallback)
    local widest = 0
    for _, label in ipairs(labels) do
        local w = text_w(label)
        if w ~= nil and w > widest then
            widest = w
        end
    end
    if widest == 0 then
        return fallback
    end
    return widest + 22
end

-- Width of the timer bars: wide enough for the longest status text.
local function bar_width()
    local widest = 0
    for _, sample in ipairs({ 'respawns in 9:59:59  (default NM)',
                              'window opens in 59:59', 'DUE - 10:00 left  (default)' }) do
        local w = text_w(sample)
        if w ~= nil and w > widest then
            widest = w
        end
    end
    if widest == 0 then
        return 300 * cfg.scale
    end
    return widest + 24
end

-- Colours, text and bar fill for one timer row. Shared by the full and condensed views.
local function row_state(t, now)
    local elapsed = now - t.killed
    local tag = ''
    if t.source == 'default' then
        tag = '  (default)'
    elseif t.source == 'nmdefault' then
        tag = '  (default NM)'
    end

    local st = {}

    if elapsed < t.min then
        local remaining      = t.min - elapsed
        local remaining_frac = remaining / t.min
        local verb           = (t.source == 'data') and 'window opens' or 'respawns'

        st.status   = string.format('%s in %s%s', verb, fmt(remaining), tag)
        st.short    = fmt(remaining)
        st.fraction = elapsed / t.min

        if remaining <= cfg.warn_seconds then
            local bright = (not cfg.flash) or (math.floor(os.clock() * 3) % 2 == 0)
            if bright then
                st.color = { 1.00, 0.30, 0.30, 1.0 }
                st.bar   = { 0.80, 0.10, 0.10, 1.0 }
            else
                st.color = { 1.00, 0.75, 0.75, 1.0 }
                st.bar   = { 0.40, 0.05, 0.05, 1.0 }
            end
        elseif remaining_frac < 0.5 then
            st.color = { 1.00, 0.72, 0.20, 1.0 }
            st.bar   = { 0.72, 0.40, 0.02, 1.0 }
        else
            st.color = { 0.40, 0.90, 0.45, 1.0 }
            st.bar   = { 0.12, 0.50, 0.18, 1.0 }
        end
    elseif t.nm_row then
        -- An NM whose timer has ended: it can be spawned again (until you dismiss it).
        st.color    = { 0.40, 0.70, 1.00, 1.0 }
        st.bar      = { 0.15, 0.35, 0.80, 1.0 }
        st.status   = 'Ready'
        st.short    = 'READY'
        st.fraction = 1.0
    elseif elapsed <= t.max then
        st.color    = { 1.00, 0.30, 0.30, 1.0 }
        st.bar      = { 0.80, 0.10, 0.10, 1.0 }
        st.status   = string.format('DUE - %s left%s', fmt(t.max - elapsed), tag)
        st.short    = 'DUE'
        st.fraction = 1.0
    else
        st.color    = { 0.65, 0.65, 0.65, 1.0 }
        st.bar      = { 0.30, 0.30, 0.30, 1.0 }
        st.status   = string.format('past by %s%s', fmt(elapsed - t.max), tag)
        st.short    = '+' .. fmt(elapsed - t.max)
        st.fraction = 1.0
    end
    return st
end

-- Draws a list of rows. Button clicks are recorded in `act` and applied afterwards.
-- Each row is three lines: the name, the timer bar, then the buttons underneath in five
-- fixed columns: Set | PH | NM | Hide | Ignore (or Dismiss for NMs). The bar is as wide
-- as the button row, so everything lines up.
local function draw_rows(list, now, act, empty_msg)
    if #list == 0 then
        imgui.TextDisabled(empty_msg)
        return
    end

    local bw     = fit_width({ 'Change', 'Dismiss', 'Ignore', 'Reset', 'Set', 'Hide' }, ROW_BTN_W * cfg.scale)
    local gap_px = 8                                   -- ImGui's default space between items
    local row_w  = math.max(bar_width(), 5 * bw + 4 * gap_px)

    local cur_key = nil

    -- Remember (for a third of a second) that the mouse is over the last item of this row.
    -- The delay stops the buttons flickering away when the mouse crosses the gaps between them.
    local function touch()
        if imgui.IsItemHovered() then
            hover_until[cur_key] = os.clock() + 0.35
        end
    end
    local function rb(label)
        return imgui.Button(label, { bw, 0 })
    end
    local function gap()
        imgui.Dummy({ bw, 0 })
    end
    local function tip(text)
        if imgui.IsItemHovered() then
            hover_until[cur_key] = os.clock() + 0.35
            imgui.SetTooltip(text)
        end
    end

    for _, t in ipairs(list) do
        local is_ph = placeholders[t.id] ~= nil
        local is_nm = nms[t.id] ~= nil
        local real  = t.id > 0                   -- custom timers without an id have a negative one

        imgui.PushID(t.key)
        cur_key = t.key

        if t.candidate then
            -- NM mode, not yet marked: no timer yet, just PH / NM / Hide / Ignore.
            -- (These keep their buttons visible: you only have 15 seconds to act.)
            imgui.Text(t.name)
            imgui.SameLine()
            imgui.TextDisabled(string.format('[%s]  id %d', t.zone, t.id))

            -- Small countdown: this row disappears when it runs out.
            local left = 1.0 - (os.clock() - (t.born or 0)) / CANDIDATE_SECONDS
            if left < 0 then left = 0 end
            imgui.PushStyleColor(ImGuiCol_PlotHistogram,
                left < 0.33 and { 0.85, 0.30, 0.30, 1.0 } or { 0.45, 0.60, 0.85, 1.0 })
            imgui.ProgressBar(left, { row_w, 5 * cfg.scale }, '')
            imgui.PopStyleColor()

            gap()                                           -- column 1 (Set) is not used here
            imgui.SameLine()
            if rb('PH') then act.mark = t end
            tip('This is the placeholder: start its timer from the kill time.')
            imgui.SameLine()
            if rb('NM') then act.mark_nm = t end
            tip('This is a notorious monster: move it to the NM section with its long timer.')
            imgui.SameLine()
            if rb('Hide') then act.hide = t end
            tip('Hide this mob for now. Restore, or turning NM mode off, brings it back.')
            imgui.SameLine()
            if rb('Ignore') then act.ignore = t end
            tip('Not a placeholder: never show this mob again (saved).')
        else
            local st    = row_state(t, now)
            local title = t.nm and string.format('%s  (%s)', t.nm, t.name) or t.name
            local ready = t.nm_row and (now - t.killed) >= t.min

            -- Line 1: name, where it is, and a small kill count.
            imgui.TextColored(st.color, title)
            touch()
            imgui.SameLine()
            if real then
                imgui.TextDisabled(string.format('[%s]  id %d', t.zone, t.id))
            else
                imgui.TextDisabled(string.format('[%s]  custom', t.zone))
            end
            if t.nm_row and nm_kills[t.id] ~= nil then
                imgui.SameLine()
                imgui.TextDisabled(string.format('total kills %d', nm_kills[t.id]))
            elseif is_ph and combined_kills(t.id) > 0 then
                local n      = combined_kills(t.id)
                local linked = ph_group[t.id] ~= nil
                imgui.SameLine()

                -- For a linked group, show how the total is made up, e.g. "linked kills 7 (3+4)".
                local split = ''
                if linked then
                    local ids = {}
                    for pid, g in pairs(ph_group) do
                        if g == ph_group[t.id] then
                            table.insert(ids, pid)
                        end
                    end
                    table.sort(ids)
                    local counts = {}
                    for _, pid in ipairs(ids) do
                        table.insert(counts, tostring(ph_kills[pid] or 0))
                    end
                    split = ' (' .. table.concat(counts, '+') .. ')'
                end
                imgui.TextDisabled(string.format('%skills %d%s  ~%s', linked and 'linked ' or '', n, split, odds_text(n)))
                if imgui.IsItemHovered() then
                    local members = ''
                    if linked then
                        local parts = {}
                        for pid, g in pairs(ph_group) do
                            if g == ph_group[t.id] then
                                local ph = placeholders[pid]
                                table.insert(parts, string.format('  %s  #%d: %d', ph and ph.name or '?', pid, ph_kills[pid] or 0))
                            end
                        end
                        table.sort(parts)
                        members = '\nLinked placeholders:\n' .. table.concat(parts, '\n')
                    end
                    imgui.SetTooltip(string.format(
                        'Chance the NM would have spawned by now: %s\n'
                        .. '(%s%% per kill, %d kills this run: 1 - (1 - %s)^%d)\n'
                        .. 'Every kill is an independent roll, so this never reaches 100%%\n'
                        .. 'and an overdue NM is not more likely on the next kill.%s',
                        odds_text(n), tostring(cfg.nm_chance), n, tostring(cfg.nm_chance / 100), n, members))
                end
            end

            -- Line 2: the timer bar.
            imgui.PushStyleColor(ImGuiCol_PlotHistogram, st.bar)
            imgui.ProgressBar(math.min(st.fraction, 1.0), { row_w, 0 }, st.status)
            imgui.PopStyleColor()

            touch()
            local show = (not cfg.hover_buttons) or (os.clock() < (hover_until[t.key] or 0))

            if show then
                -- Line 3: the buttons, in their fixed columns.
                -- column 1: Set
                if not t.custom then
                    if rb('Set') then
                        if t.nm_row then
                            begin_edit('nm_name', t.name, nm_timers[t.name:lower()] or t.min)
                        else
                            begin_edit('name', t.name, user_timers[t.name:lower()] or t.min)
                        end
                    end
                    tip(t.nm_row and 'Set this NM\'s respawn minimum.' or 'Set the respawn timer for this mob name.')
                else
                    gap()
                end

                -- column 2: PH
                imgui.SameLine()
                if real and not t.nm_row then
                    if toggle_btn('PH##ph', is_ph, bw) then act.toggle_ph = t end
                    tip(is_ph and 'Marked as a placeholder. Click to unmark.' or 'Mark this mob (by ID) as a placeholder.')
                else
                    gap()
                end

                -- column 3: NM
                imgui.SameLine()
                if real then
                    if toggle_btn('NM##nm', is_nm, bw) then act.toggle_nm = t end
                    tip(is_nm and 'Marked as an NM. Click to unmark.' or 'Mark this mob (by ID) as an NM and move it to the NM section.')
                else
                    gap()
                end

                -- column 4: Link (marked placeholders), otherwise Hide
                imgui.SameLine()
                if t.nm_row then
                    gap()
                elseif is_ph and real then
                    local linked = ph_group[t.id] ~= nil
                    local open   = link_panel ~= nil and link_panel.src == t.id
                    local clicked
                    if open then
                        imgui.PushStyleColor(ImGuiCol_Button, { 0.72, 0.40, 0.02, 1.0 })
                        clicked = rb('Close##lnk')
                        imgui.PopStyleColor()
                    else
                        clicked = toggle_btn(linked and 'Linked##lnk' or 'Link##lnk', linked, bw)
                    end
                    if clicked then
                        if open then
                            link_panel = nil
                        else
                            editing = nil
                            custom  = nil
                            link_panel = { src = t.id, buf = { '' }, sel = {}, err = nil, note = nil, focus = true }
                        end
                    end
                    tip(open and 'Close the link box.'
                        or (linked and 'Linked. Open the box to add or remove linked placeholders.'
                                    or 'Open a box to link this placeholder with another one, so their kills count together.'))
                else
                    if rb('Hide') then
                        if real then act.hide = t else act.remove = t end
                    end
                    tip(real and 'Hide this mob for now. In NM mode it stays hidden until NM mode is turned off or you press Restore.'
                              or 'Remove this timer.')
                end

                -- column 5: Hide (placeholders), Ignore, or Dismiss / X for NMs
                imgui.SameLine()
                if t.nm_row then
                    if ready then
                        imgui.PushStyleColor(ImGuiCol_Button, { 0.15, 0.35, 0.80, 1.0 })
                        local clicked = rb('Dismiss')
                        imgui.PopStyleColor()
                        if clicked then act.remove = t end
                        tip('Clear this NM timer.')
                    else
                        if rb('X') then act.remove = t end
                        tip('Remove this running NM timer.')
                    end
                elseif is_ph and real then
                    if rb('Hide') then act.hide = t end
                    tip('Hide this mob for now. In NM mode it stays hidden until NM mode is turned off or you press Restore.')
                elseif real then
                    if rb('Ignore') then act.ignore = t end
                    tip('Never show this mob again in NM mode (saved). Restore brings it back.')
                else
                    gap()
                end
            end
        end

        imgui.Spacing()
        imgui.PopID()
    end
end

-- Condensed view: no buttons except the one that brings the full view back, and
-- one slim line per timer. Ordinary timers first, a thin line, then the NMs.
local function draw_condensed(list, now, k)
    local pushed = 0
    if ImGuiStyleVar_ItemSpacing ~= nil and pcall(imgui.PushStyleVar, ImGuiStyleVar_ItemSpacing, { 4, 1 }) then
        pushed = pushed + 1
    end
    if ImGuiStyleVar_FramePadding ~= nil and pcall(imgui.PushStyleVar, ImGuiStyleVar_FramePadding, { 3, 1 }) then
        pushed = pushed + 1
    end

    if imgui.SmallButton('+##expand') then
        set_condensed(false)
    end
    if imgui.IsItemHovered() then
        imgui.SetTooltip('Back to the full window.')
    end

    local width = 190 * cfg.scale * k
    local shown = 0

    local function draw_group(want_nm)
        local count = 0
        for _, t in ipairs(list) do
            if not t.candidate and (t.nm_row or false) == want_nm then
                local st    = row_state(t, now)
                local label = string.format('%s%s  %s', want_nm and 'NM ' or '', t.name:sub(1, 20), st.short)
                imgui.PushStyleColor(ImGuiCol_PlotHistogram, st.bar)
                imgui.ProgressBar(math.min(st.fraction, 1.0), { width, 0 }, label)
                imgui.PopStyleColor()
                count = count + 1
            end
        end
        return count
    end

    local first = draw_group(false)
    if first > 0 then
        imgui.Separator()
    end
    local second = draw_group(true)
    shown = first + second

    if shown == 0 then
        imgui.SameLine()
        imgui.TextDisabled('no timers')
    end

    if pushed > 0 then
        imgui.PopStyleVar(pushed)
    end
end

-- The "Add custom" form: name, duration, and (when known) the mob's id.
local function draw_custom_panel()
    imgui.Text('Add a custom timer')

    if custom.focus then
        imgui.SetKeyboardFocusHere()
        custom.focus = false
    end
    imgui.InputText('Name##cust_name', custom.name_buf, 64)
    local entered = imgui.InputText('Time##cust_time', custom.time_buf, 32, ImGuiInputTextFlags_EnterReturnsTrue)
    imgui.TextDisabled('time: 15m   1h30m   90s   10:00   (a plain number = minutes)')
    imgui.InputText('Mob ID (optional)##cust_id', custom.id_buf, 16)

    local name  = custom.name_buf[1] or ''
    local lname = name:lower()
    if lname ~= custom.last_name then            -- typing a different name resets the id choice
        custom.last_name = lname
        custom.sel_id    = nil
    end

    local ids = (name ~= '') and known_ids(name) or {}
    local chosen = nil

    local function id_text(k)
        local text = string.format('%d  [%s]', k.id, k.zone)
        if nms[k.id] ~= nil then text = text .. '  NM' end
        if placeholders[k.id] ~= nil then text = text .. '  PH' end
        return text
    end

    if #ids == 1 then
        chosen = ids[1].id
        imgui.TextColored({ 0.40, 0.90, 0.45, 1.0 }, 'ID found: ' .. id_text(ids[1]))
    elseif #ids > 1 then
        imgui.Text(string.format('%d IDs known for this name. Pick one:', #ids))
        for _, k in ipairs(ids) do
            if toggle_button(id_text(k) .. '##cid' .. k.id, custom.sel_id == k.id) then
                custom.sel_id = (custom.sel_id == k.id) and nil or k.id
            end
        end
        chosen = custom.sel_id
        if chosen == nil then
            imgui.TextDisabled('None picked: the timer will run without an ID.')
        end
    elseif name ~= '' then
        imgui.TextDisabled('No known ID for that name. The timer will run without one.')
    end

    -- A typed mob id wins over the one found or picked above.
    local typed_bad  = false
    local typed_text = ((custom.id_buf[1] or ''):gsub('%s+', ''))
    if typed_text ~= '' then
        local typed = tonumber(typed_text)         -- decimal, or hex like 0x01001234
        if typed == nil or typed <= 0 or typed ~= math.floor(typed) then
            typed_bad = true
            imgui.TextColored({ 1.0, 0.4, 0.4, 1.0 }, 'Mob ID must be a whole number (decimal or 0x hex).')
        else
            chosen = math.floor(typed)
            imgui.TextColored({ 0.40, 0.90, 0.45, 1.0 }, string.format('Using typed ID %d', chosen))
        end
    else
        imgui.TextDisabled('Mob ID blank: the ID found or picked above is used (if any).')
    end

    if custom.err then
        imgui.TextColored({ 1.0, 0.4, 0.4, 1.0 }, custom.err)
    end

    local start  = imgui.Button('Start timer')
    imgui.SameLine()
    local cancel = imgui.Button('Cancel##cust')

    if cancel then
        custom = nil
    elseif start or entered then
        local secs = parse_time(custom.time_buf[1])
        if name == '' then
            custom.err = 'Enter a name.'
        elseif typed_bad then
            custom.err = 'Fix the mob ID.'
        elseif secs == nil or secs <= 0 then
            custom.err = 'Could not read that time.'
        else
            add_custom(name, secs, chosen)
            custom = nil
        end
    end
    imgui.Separator()
end

-- The Link box: type the id of another placeholder, or pick from the marked
-- placeholders in this zone. Everything you link shares one kill count.
local function draw_link_panel()
    local src  = link_panel.src
    local me   = placeholders[src]
    local zone = current_zone_name()

    imgui.Text(string.format('Link %s  #%d with another placeholder', me and me.name or '?', src))

    -- Who is already linked to this one
    local group = ph_group[src]
    if group ~= nil then
        local members = {}
        for pid, g in pairs(ph_group) do
            if g == group and pid ~= src then
                table.insert(members, pid)
            end
        end
        table.sort(members)
        imgui.TextDisabled('Linked with:')
        for _, pid in ipairs(members) do
            local ph = placeholders[pid]
            imgui.Text(string.format('   %s  #%d   (%d kills)', ph and ph.name or '?', pid, ph_kills[pid] or 0))
            imgui.SameLine()
            if imgui.SmallButton('Unlink##unl' .. pid) then
                unlink_id(pid)
                link_panel.note = string.format('Unlinked #%d.', pid)
            end
        end
    end

    -- Type an id
    if link_panel.focus then
        imgui.SetKeyboardFocusHere()
        link_panel.focus = false
    end
    imgui.Text('Other placeholder ID:')
    imgui.SameLine()
    local entered = imgui.InputText('##lk_id', link_panel.buf, 16, ImGuiInputTextFlags_EnterReturnsTrue)

    -- Or pick from this zone's marked placeholders
    imgui.TextDisabled(string.format('Placeholders marked in %s:', zone))
    local choices = {}
    for pid, ph in pairs(placeholders) do
        if pid ~= src and ph.zone == zone and (group == nil or ph_group[pid] ~= group) then
            table.insert(choices, pid)
        end
    end
    table.sort(choices)
    if #choices == 0 then
        imgui.TextDisabled('   none (mark more placeholders with the PH button, or type an id above)')
    end
    for _, pid in ipairs(choices) do
        local ph    = placeholders[pid]
        local label = string.format('%s  #%d##pick%d', ph.name, pid, pid)
        if toggle_button(label, link_panel.sel[pid] == true) then
            link_panel.sel[pid] = (link_panel.sel[pid] ~= true) and true or nil
        end
    end

    if link_panel.err then
        imgui.TextColored({ 1.0, 0.4, 0.4, 1.0 }, link_panel.err)
    elseif link_panel.note then
        imgui.TextColored({ 0.40, 0.90, 0.45, 1.0 }, link_panel.note)
    end

    local do_link = imgui.Button('Link selected##lk')
    imgui.SameLine()
    local close = imgui.Button('Close##lkclose')

    if close then
        link_panel = nil
    elseif do_link or entered then
        local ids = {}
        for pid in pairs(link_panel.sel) do
            table.insert(ids, pid)
        end

        local typed = (link_panel.buf[1] or ''):gsub('%s+', '')
        link_panel.err, link_panel.note = nil, nil

        if typed ~= '' then
            local n = tonumber(typed)                      -- decimal, or hex like 0x01001234
            if n == nil or n <= 0 or n ~= math.floor(n) then
                link_panel.err = 'That is not a valid mob ID.'
            elseif n == src then
                link_panel.err = 'That is this placeholder.'
            elseif placeholders[n] == nil then
                local name, id_zone = name_for_id(n)
                if name ~= nil then
                    mark_placeholder(n, name, id_zone or zone, nil)   -- seen this session: mark it for you
                    table.insert(ids, n)
                else
                    link_panel.err = string.format('#%d is not a marked placeholder. Mark it first (PH button).', n)
                end
            else
                table.insert(ids, n)
            end
        end

        if link_panel.err == nil then
            if #ids == 0 then
                link_panel.err = 'Pick a placeholder from the list or type an ID.'
            else
                for _, pid in ipairs(ids) do
                    link_ids(src, pid)
                end
                link_panel.sel  = {}
                link_panel.buf  = { '' }
                link_panel.note = string.format('Linked %d placeholder(s). Their kills now count together.', #ids)
            end
        end
    end
    imgui.Separator()
end

-- Colour for the condensed window's corners, from what you are targeting.
local function target_color(tgt)
    if tgt == nil then
        return nil
    end
    if ignored[tgt.id] ~= nil or nm_cleared[tgt.id] ~= nil then
        return { 0.55, 0.55, 0.55, 1.0 }          -- hidden: grey
    end
    if nms[tgt.id] ~= nil then
        return { 1.00, 0.72, 0.20, 1.0 }          -- known NM: amber
    end
    if placeholders[tgt.id] ~= nil then
        return { 0.25, 1.00, 0.30, 1.0 }          -- known tagged PH: green
    end
    return { 1.0, 1.0, 1.0, 1.0 }                 -- anything else: white
end

-- Short bracket marks in the four corners of the current window.
local function draw_corners(color)
    local dl = imgui.GetWindowDrawList()
    local px, py = imgui.GetWindowPos()
    local w, h   = imgui.GetWindowSize()
    if type(px) == 'table' then px, py = px[1], px[2] end
    if type(w)  == 'table' then w,  h  = w[1],  w[2]  end

    local col = imgui.GetColorU32(color)
    local len, th = 10, 3.0
    local x2, y2 = px + w, py + h

    dl:AddLine({ px, py },  { px + len, py },  col, th)
    dl:AddLine({ px, py },  { px, py + len },  col, th)
    dl:AddLine({ x2, py },  { x2 - len, py },  col, th)
    dl:AddLine({ x2, py },  { x2, py + len },  col, th)
    dl:AddLine({ px, y2 },  { px + len, y2 },  col, th)
    dl:AddLine({ px, y2 },  { px, y2 - len },  col, th)
    dl:AddLine({ x2, y2 },  { x2 - len, y2 },  col, th)
    dl:AddLine({ x2, y2 },  { x2, y2 - len },  col, th)
end

ashita.events.register('d3d_present', 'eggtimer_present', function ()
    local now = os.time()

    -- Forget expired hover marks now and then.
    if os.clock() - last_hover_gc > 30 then
        last_hover_gc = os.clock()
        local clock = os.clock()
        for key, expiry in pairs(hover_until) do
            if expiry < clock then
                hover_until[key] = nil
            end
        end
    end

    -- Remember what you target, so Add custom can offer its id later.
    local tgt = get_current_target()
    if tgt ~= nil and tgt.id ~= last_target_id then
        last_target_id = tgt.id
        if tgt.id >= 0x01000000 then             -- mobs and NPCs (player ids are lower)
            remember(tgt.name, tgt.id, current_zone_name())
        end
    end

    -- Pre-chime: a known placeholder's timer is about to end.
    for _, t in ipairs(timers) do
        local age = now - t.killed
        if not t.pre_warned and not t.candidate and not t.nm_row
           and (placeholders[t.id] ~= nil or t.source == 'data')
           and t.min > cfg.warn_seconds
           and age >= (t.min - cfg.warn_seconds) and age < t.min then
            t.pre_warned = true
            play_warn()
            say(string.format('%s is due in %ds.', t.nm or t.name, t.min - age))
        end
    end

    -- Ding, the moment a timer finishes (works with the window hidden).
    for _, t in ipairs(timers) do
        if (now - t.killed) >= t.min and not t.announced then
            t.announced = true
            say(string.format('%s is due.', t.nm or t.name))
            play_ding()
        end
    end

    -- Clean up. Farm mode removes a timer the moment it ends (NM timers are kept).
    for i = #timers, 1, -1 do
        local t       = timers[i]
        local age     = now - t.killed
        local expired
        if t.nm_row then
            expired = age > (t.max + NM_KEEP_AFTER_DUE)
        else
            -- 3 minutes after the timer ends (or when its window closes, if that is later).
            expired = age > math.max(t.max, t.min + PAST_DUE_SECONDS)
        end
        if t.candidate then
            expired = (os.clock() - (t.born or 0)) >= CANDIDATE_SECONDS
        end
        local farmed  = cfg.farm and not t.candidate and not t.nm_row and age >= t.min
        if expired or farmed then
            table.remove(timers, i)
        end
    end

    if link_panel ~= nil and placeholders[link_panel.src] == nil then
        link_panel = nil
    end

    if not visible[1] then
        return
    end

    local sorted = {}
    for _, t in ipairs(timers) do
        table.insert(sorted, t)
    end
    table.sort(sorted, function (a, b)
        if (a.candidate or false) ~= (b.candidate or false) then
            return not a.candidate                    -- real timers first
        end
        return (a.killed + a.min) < (b.killed + b.min)
    end)

    local flags = ImGuiWindowFlags_AlwaysAutoResize
    if cfg.condensed then
        flags = bit.bor(flags, ImGuiWindowFlags_NoTitleBar)
    end

    -- Condensed mode: the box outline takes its colour from your target.
    local border = nil
    local pushed_colors, pushed_vars = 0, 0
    if cfg.condensed then
        border = target_color(tgt)
        if border ~= nil then
            imgui.PushStyleColor(ImGuiCol_Border, border)
            pushed_colors = 1
            if ImGuiStyleVar_WindowBorderSize ~= nil and pcall(imgui.PushStyleVar, ImGuiStyleVar_WindowBorderSize, 2.0) then
                pushed_vars = 1
            end
        end
    end

    imgui.SetNextWindowSize({ 380, 0 }, ImGuiCond_FirstUseEver)
    local font_pushed = false
    if imgui.Begin('Eggtimer', visible, flags) then
        local k = cfg.condensed and CONDENSED_K or 1.0
        font_pushed = apply_text_scale(cfg.scale * k)

        if cfg.condensed then
            -- ---------------------------------------------------------------
            -- Condensed: slim lines only, one button to get back.
            -- ---------------------------------------------------------------
            draw_condensed(sorted, now, k)
            if border ~= nil then
                pcall(draw_corners, border)
            end
        else
            -- ---------------------------------------------------------------
            -- Full window
            -- ---------------------------------------------------------------

            local hw = fit_width({ 'Pre-chime: OFF', 'NM mode: OFF', 'Restore (99)', 'Add custom', 'Condense', 'Sound: OFF' },
                                 HDR_BTN_W * cfg.scale)                   -- every big button is this wide
            local bw = fit_width({ 'Change', 'Dismiss', 'Ignore', 'Reset', 'Set', 'Hide' }, ROW_BTN_W * cfg.scale)
            local function tip(text)
                if imgui.IsItemHovered() then
                    imgui.SetTooltip(text)
                end
            end

            -- Always visible: the show/hide switch and your current target.
            local cw = fit_width({ 'v Controls', '> Controls', 'Condense' }, 100 * cfg.scale)
            if imgui.Button(cfg.show_controls and 'v Controls##ctl' or '> Controls##ctl', { cw, 0 }) then
                cfg.show_controls = not cfg.show_controls
                save_config()
            end
            tip('Show or hide all the buttons above the timers.')
            imgui.SameLine()
            if imgui.Button('Condense##cond', { cw, 0 }) then
                set_condensed(true)
            end
            tip('Shrink to a buttonless list of slim timers.')

            imgui.SameLine()
            if tgt ~= nil then
                local color = { 1.0, 1.0, 1.0, 1.0 }
                local tag   = ''
                if nms[tgt.id] ~= nil then
                    color = { 1.00, 0.72, 0.20, 1.0 }
                    tag   = ' [NM]'
                elseif placeholders[tgt.id] ~= nil then
                    color = { 0.25, 1.00, 0.30, 1.0 }
                    tag   = ' [PH]'
                elseif ignored[tgt.id] ~= nil then
                    color = { 0.55, 0.55, 0.55, 1.0 }
                    tag   = ' [hidden]'
                elseif nm_cleared[tgt.id] ~= nil then
                    color = { 0.55, 0.55, 0.55, 1.0 }
                    tag   = ' [cleared]'
                end
                imgui.Text('Target:')
                imgui.SameLine()
                imgui.TextColored(color, string.format('%s  #%d%s', tgt.name:sub(1, 20), tgt.id, tag))
            else
                imgui.TextDisabled('Target: none')
            end
            imgui.Separator()

            if cfg.show_controls then
                -- Three buttons per row.
                -- Row 1: Sound | Flash | Farm
                if toggle_btn(cfg.sound and 'Sound: ON##sound' or 'Sound: OFF##sound', cfg.sound, hw) then
                    cfg.sound = not cfg.sound
                    save_config()
                end
                imgui.SameLine()
                if toggle_btn(cfg.flash and 'Flash: ON##flash' or 'Flash: OFF##flash', cfg.flash, hw) then
                    cfg.flash = not cfg.flash
                    save_config()
                end
                imgui.SameLine()
                if toggle_btn(cfg.farm and 'Farm: ON##farm' or 'Farm: OFF##farm', cfg.farm, hw) then
                    cfg.farm = not cfg.farm
                    save_config()
                end
                tip('Farm mode: deletes each timer the moment it ends. NM timers are kept.')

                -- Row 2: NM mode | Chat | Pre-chime
                if toggle_btn(cfg.nm_mode and 'NM mode: ON##nm' or 'NM mode: OFF##nm', cfg.nm_mode, hw) then
                    cfg.nm_mode = not cfg.nm_mode
                    apply_nm_mode()
                    save_config()
                end
                tip('Only marked placeholders get timers. Other kills show PH / NM / Hide / Ignore buttons.')
                imgui.SameLine()
                if toggle_btn(cfg.chat and 'Chat: ON##chat' or 'Chat: OFF##chat', cfg.chat, hw) then
                    cfg.chat = not cfg.chat
                    save_config()
                end
                tip('Automatic chat messages from this addon. /egg command replies always print.')
                imgui.SameLine()
                if toggle_btn(cfg.prechime and 'Pre-chime: ON##pre' or 'Pre-chime: OFF##pre', cfg.prechime, hw) then
                    cfg.prechime = not cfg.prechime
                    save_config()
                end
                tip(string.format('A chime %d seconds before a known placeholder is due.', cfg.warn_seconds))

                -- Row 3 (only when needed): Clear (NM mode) | Restore (something is hidden)
                local hidden_n = count_hidden()
                if cfg.nm_mode or hidden_n > 0 then
                    if cfg.nm_mode then
                        if imgui.Button('Clear##nmclear', { hw, 0 }) then
                            clear_nm_displayed()
                        end
                        tip('Hide all unmarked mobs on screen. They return when NM mode is turned off.')
                    else
                        imgui.Dummy({ hw, 0 })
                    end
                    if hidden_n > 0 then
                        imgui.SameLine()
                        if imgui.Button(string.format('Restore (%d)##restore', hidden_n), { hw, 0 }) then
                            restore_hidden()
                        end
                        tip(cfg.nm_mode
                            and 'Un-hide every hidden mob. They show again on their next kill.'
                            or  'Un-hide every hidden mob and bring back their timers.')
                    end
                end

                imgui.Separator()

                -- Default timers, side by side
                imgui.Text('Default respawn:')
                imgui.SameLine()
                imgui.TextColored({ 1.0, 1.0, 1.0, 1.0 }, fmt(cfg.default_respawn))
                imgui.SameLine()
                if imgui.Button('Change##default', { bw, 0 }) then
                    begin_edit('default', nil, cfg.default_respawn)
                end
                imgui.SameLine()
                imgui.Text('     NM default:')
                imgui.SameLine()
                imgui.TextColored({ 1.0, 1.0, 1.0, 1.0 }, fmt(cfg.nm_default))
                imgui.SameLine()
                if imgui.Button('Change##nmdefault', { bw, 0 }) then
                    begin_edit('nm_default', nil, cfg.nm_default)
                end

                -- Scale and Add custom on one line
                local small = fit_width({ '-', '+' }, 26 * cfg.scale)
                imgui.Text('Scale:')
                imgui.SameLine()
                if imgui.Button('-##scale', { small, 0 }) then
                    set_scale(cfg.scale - 0.1)
                end
                imgui.SameLine()
                imgui.Text(string.format('%d%%', math.floor(cfg.scale * 100 + 0.5)))
                imgui.SameLine()
                if imgui.Button('+##scale', { small, 0 }) then
                    set_scale(cfg.scale + 0.1)
                end
                imgui.SameLine()
                if imgui.Button('Reset##scale', { bw, 0 }) then
                    set_scale(1.0)
                end
                imgui.SameLine()
                if imgui.Button('Add custom##addcustom', { hw, 0 }) then
                    editing = nil
                    link_panel = nil
                    custom = {
                        name_buf  = { tgt and tgt.name or '' },
                        time_buf  = { '' },
                        id_buf    = { '' },
                        sel_id    = nil,
                        last_name = (tgt and tgt.name or ''):lower(),
                        err       = nil,
                        focus     = true,
                    }
                end
                tip('Create a timer yourself: a name, a duration and, if you like, a mob ID.')
                imgui.Separator()
            end

            if editing ~= nil then
                draw_editor()
            end
            if custom ~= nil then
                draw_custom_panel()
            end
            if link_panel ~= nil then
                draw_link_panel()
            end

            local normal, nm_list = {}, {}
            for _, t in ipairs(sorted) do
                if t.nm_row then
                    table.insert(nm_list, t)
                else
                    table.insert(normal, t)
                end
            end

            local nm_due = 0
            for _, t in ipairs(nm_list) do
                if (now - t.killed) >= t.min then
                    nm_due = nm_due + 1
                end
            end

            local act = {}

            -- Ordinary timers
            imgui.TextColored({ 0.60, 0.80, 1.00, 1.0 }, string.format('Timers (%d)', #normal))
            imgui.Separator()
            draw_rows(normal, now, act,
                cfg.nm_mode and 'NM mode: kill a mob, then press PH or NM to mark it,\nor Hide / Ignore it. Unmarked kills go after 15 seconds.'
                             or 'Nothing killed yet.')

            -- NM timers, in their own section (only while some NM is on cooldown or ready)
            if #nm_list > 0 then
                imgui.Spacing()
                imgui.Separator()
                local nm_header = string.format('NMs (%d)', #nm_list)
                if nm_due > 0 then
                    nm_header = nm_header .. string.format('   [%d ready]', nm_due)
                end
                imgui.TextColored({ 1.00, 0.72, 0.20, 1.0 }, nm_header)
                imgui.Separator()
                draw_rows(nm_list, now, act, '')
            end

            -- Apply clicks after drawing, so the lists aren't changed mid-draw.
            if act.mark ~= nil then
                mark_placeholder(act.mark.id, act.mark.name, act.mark.zone, act.mark.killed)
            end
            if act.mark_nm ~= nil then
                mark_nm(act.mark_nm.id, act.mark_nm.name, act.mark_nm.zone, act.mark_nm.killed)
            end
            if act.hide ~= nil then
                hide_mob(act.hide.id)
            end
            if act.ignore ~= nil then
                ignore_mob(act.ignore.id)
            end

            if act.toggle_ph ~= nil then
                local t = act.toggle_ph
                if placeholders[t.id] ~= nil then
                    unmark_placeholder(t.id)
                else
                    mark_placeholder(t.id, t.name, t.zone, t.killed)
                end
            end
            if act.toggle_nm ~= nil then
                local t = act.toggle_nm
                if nms[t.id] ~= nil then
                    unmark_nm(t.id)
                else
                    mark_nm(t.id, t.name, t.zone, t.killed)
                end
            end
            if act.remove ~= nil then
                for i = #timers, 1, -1 do
                    if timers[i] == act.remove then
                        table.remove(timers, i)
                    end
                end
                if act.remove.nm_row then
                    save_config()
                end
            end
        end

        if font_pushed then
            imgui.PopFont()
        end
    end
    imgui.End()

    if pushed_vars > 0 then
        imgui.PopStyleVar(pushed_vars)
    end
    if pushed_colors > 0 then
        imgui.PopStyleColor(pushed_colors)
    end
end)

--------------------------------------------------------------------------------
-- Commands
--------------------------------------------------------------------------------

local function show_help()
    say('/egg                         show or hide the window')
    say('/egg default <time>          timer for monsters with none set (now ' .. fmt(cfg.default_respawn) .. ')')
    say('/egg set <time> <name>       set and save a timer for one monster name')
    say('/egg unset <name>            forget a saved timer')
    say('/egg list                    show saved timers')
    say('/egg only                    toggle: track only monsters with a timer set')
    say('/egg flash [on|off]          flash the bar near the end (now ' .. (cfg.flash and 'on' or 'off') .. ')')
    say('/egg warn <seconds>          when flashing starts (now ' .. cfg.warn_seconds .. 's before the end)')
    say('/egg sound [on|off|test]     ding when a timer finishes (now ' .. (cfg.sound and 'on' or 'off') .. ')')
    say('/egg farm [on|off]           farm mode: delete each timer the moment it ends (now ' .. (cfg.farm and 'on' or 'off') .. ')')
    say('/egg scale <0.6-2.5>         window scale (now ' .. string.format('%.2f', cfg.scale) .. ')')
    say('/egg nm [on|off]             NM mode: only placeholders get timers (now ' .. (cfg.nm_mode and 'on' or 'off') .. ')')
    say('/egg ph [list]               list saved placeholders (by mob id)')
    say('/egg ph add <id> <name>      mark a mob id as a placeholder')
    say('/egg ph remove <id>          unmark a placeholder')
    say('/egg ignore [list|clear]     mobs hidden for good in NM mode')
    say('/egg ignore remove <id>      show a hidden mob again')
    say('/egg nmdefault <time>        default NM respawn minimum (now ' .. fmt(cfg.nm_default) .. ')')
    say('/egg nmset <time> <name>     set and save the respawn minimum for one NM')
    say('/egg nmwindow <time>         how long an NM stays DUE after its minimum (now ' .. fmt(cfg.nm_window) .. ')')
    say('/egg nmlist                  list saved NMs')
    say('/egg nmadd <id> <name>       mark a mob id as an NM (no timer started)')
    say('/egg nmremove <id>           unmark an NM')
    say('/egg clear all               also remove NM timers')
    say('/egg condensed [on|off]      slim, buttonless view (click + in the window to come back)')
    say('/egg restore                 un-hide every hidden mob (timers return outside NM mode)')
    say('/egg hover [on|off]          timer buttons only show on mouse-over (now ' .. (cfg.hover_buttons and 'on' or 'off') .. ')')
    say('/egg chance <percent>        NM spawn chance per placeholder kill (now ' .. tostring(cfg.nm_chance) .. '%)')
    say('/egg kills reset             start the placeholder kill counts over')
    say('/egg link <id> <id> [id...]  count these placeholders\' kills together')
    say('/egg unlink <id>             take a placeholder out of its group')
    say('/egg links                   list linked placeholder groups')
    say('/egg chat [on|off]           automatic chat messages (command replies always print)')
    say('/egg prechime [on|off]       chime before a known placeholder is due (now ' .. (cfg.prechime and 'on' or 'off') .. ')')
    say('/egg add <time> <name>       start a custom timer (uses the mob id if exactly one is known)')
    say('/egg clear                   remove all rows')
    say('/egg test <name>             add a fake kill')
    say('/egg debug [all|off]         print kill detection')
    say('/egg reload                  reload ph_data.lua')
    say('<time> examples: 15  15m  1h30m  90s  10:00   (a plain number = minutes)')
end

ashita.events.register('command', 'eggtimer_command', function (e)
    local args = e.command:args()
    if #args == 0 or not (args[1]:ieq('/egg') or args[1]:ieq('/eggtimer') or args[1]:ieq('/nmt')) then
        return
    end
    e.blocked = true
    in_command = true

    local sub = args[2] and args[2]:lower() or ''

    if sub == '' then
        visible[1] = not visible[1]

    elseif sub == 'help' then
        show_help()

    elseif sub == 'clear' then
        local all = args[3] and args[3]:lower() == 'all'
        for i = #timers, 1, -1 do
            if all or not timers[i].nm_row then
                table.remove(timers, i)
            end
        end
        if all then
            save_config()
        end
        say(all and 'Cleared everything, including NM timers.' or 'Cleared. NM timers kept (use /egg clear all).')

    elseif sub == 'default' then
        local secs = parse_time(args[3])
        if secs == nil or secs <= 0 then
            say('Usage: /egg default <time>   e.g. /egg default 15m')
        else
            set_default(secs)
        end

    elseif sub == 'set' then
        local secs = parse_time(args[3])
        local name = table.concat(args, ' ', 4)
        if secs == nil or secs <= 0 or name == '' then
            say('Usage: /egg set <time> <monster name>   e.g. /egg set 15m Goblin Tinkerer')
        else
            set_user_timer(name, secs)
        end

    elseif sub == 'unset' then
        local name = table.concat(args, ' ', 3)
        if name == '' or user_timers[name:lower()] == nil then
            say('No saved timer with that name. See /egg list.')
        else
            user_timers[name:lower()] = nil
            save_config()
            say(string.format('Removed the saved timer for %s.', name))
        end

    elseif sub == 'list' then
        local any = false
        for name, secs in pairs(user_timers) do
            say(string.format('%s = %s', name, fmt(secs)))
            any = true
        end
        if not any then
            say('No saved timers. Default is ' .. fmt(cfg.default_respawn) .. '.')
        end

    elseif sub == 'flash' then
        local mode = args[3] and args[3]:lower() or ''
        if mode == 'on' then cfg.flash = true
        elseif mode == 'off' then cfg.flash = false
        else cfg.flash = not cfg.flash end
        save_config()
        say('Flashing ' .. (cfg.flash and 'on.' or 'off.'))

    elseif sub == 'warn' then
        local n = tonumber(args[3])
        if n == nil or n < 1 then
            say('Usage: /egg warn <seconds>   e.g. /egg warn 30')
        else
            cfg.warn_seconds = math.floor(n)
            save_config()
            say(string.format('Flashing starts %ds before the end.', cfg.warn_seconds))
        end

    elseif sub == 'sound' then
        local mode = args[3] and args[3]:lower() or ''
        if mode == 'test' then
            local was = cfg.sound
            cfg.sound = true
            play_ding()
            cfg.sound = was
        else
            if mode == 'on' then cfg.sound = true
            elseif mode == 'off' then cfg.sound = false
            else cfg.sound = not cfg.sound end
            save_config()
            say('Sound ' .. (cfg.sound and 'on.' or 'off.'))
        end

    elseif sub == 'farm' then
        local mode = args[3] and args[3]:lower() or ''
        if mode == 'on' then cfg.farm = true
        elseif mode == 'off' then cfg.farm = false
        else cfg.farm = not cfg.farm end
        save_config()
        say('Farm mode ' .. (cfg.farm and 'on.' or 'off.'))

    elseif sub == 'scale' then
        local n = tonumber(args[3])
        if n == nil then
            say('Usage: /egg scale <0.6-2.5>   e.g. /egg scale 1.5')
        else
            set_scale(n)
            say(string.format('Scale set to %.2f.', cfg.scale))
        end

    elseif sub == 'chat' then
        local mode = args[3] and args[3]:lower() or ''
        if mode == 'on' then cfg.chat = true
        elseif mode == 'off' then cfg.chat = false
        else cfg.chat = not cfg.chat end
        save_config()
        say('Automatic chat messages ' .. (cfg.chat and 'on.' or 'off.'))

    elseif sub == 'prechime' then
        local mode = args[3] and args[3]:lower() or ''
        if mode == 'on' then cfg.prechime = true
        elseif mode == 'off' then cfg.prechime = false
        else cfg.prechime = not cfg.prechime end
        save_config()
        say('Pre-chime ' .. (cfg.prechime and 'on.' or 'off.'))

    elseif sub == 'chance' then
        local n = tonumber(args[3])
        if n == nil or n <= 0 or n > 100 then
            say('Usage: /egg chance <percent>   e.g. /egg chance 15   (now ' .. tostring(cfg.nm_chance) .. '%)')
        else
            cfg.nm_chance = n
            save_config()
            say(string.format('NM spawn chance set to %s%% per placeholder kill.', tostring(n)))
        end

    elseif sub == 'link' then
        local first = tonumber(args[3])
        if first == nil or tonumber(args[4]) == nil then
            say('Usage: /egg link <id> <id> [id...]   (ids of marked placeholders; see /egg ph list)')
        else
            local linked = 0
            for i = 4, #args do
                local other = tonumber(args[i])
                if other ~= nil then
                    link_ids(math.floor(first), math.floor(other))
                    linked = linked + 1
                end
            end
            say(string.format('Linked %d placeholder(s) with id %d.', linked, math.floor(first)))
        end

    elseif sub == 'unlink' then
        local id = tonumber(args[3])
        if id ~= nil and ph_group[math.floor(id)] ~= nil then
            unlink_id(math.floor(id))
            say(string.format('id %d unlinked.', math.floor(id)))
        else
            say('That id is not linked. See /egg links.')
        end

    elseif sub == 'links' then
        local groups, order = {}, {}
        for id, g in pairs(ph_group) do
            if groups[g] == nil then
                groups[g] = {}
                table.insert(order, g)
            end
            table.insert(groups[g], id)
        end
        table.sort(order)
        if #order == 0 then
            say('No linked placeholders.')
        end
        for _, g in ipairs(order) do
            table.sort(groups[g])
            local names = {}
            for _, id in ipairs(groups[g]) do
                local ph = placeholders[id]
                table.insert(names, string.format('%s #%d (%d)', ph and ph.name or '?', id, ph_kills[id] or 0))
            end
            say(string.format('group %d, %d kills: %s', g, combined_kills(groups[g][1]), table.concat(names, ', ')))
        end

    elseif sub == 'kills' then
        if args[3] and args[3]:lower() == 'reset' then
            ph_kills, ph_last = {}, {}
            say('Placeholder kill counts reset.')
        else
            say('Usage: /egg kills reset')
        end

    elseif sub == 'hover' then
        local mode = args[3] and args[3]:lower() or ''
        if mode == 'on' then cfg.hover_buttons = true
        elseif mode == 'off' then cfg.hover_buttons = false
        else cfg.hover_buttons = not cfg.hover_buttons end
        save_config()
        say('Timer buttons ' .. (cfg.hover_buttons and 'show only on mouse-over.' or 'always show.'))

    elseif sub == 'restore' then
        restore_hidden()

    elseif sub == 'condensed' then
        local mode = args[3] and args[3]:lower() or ''
        if mode == 'on' then set_condensed(true)
        elseif mode == 'off' then set_condensed(false)
        else set_condensed(not cfg.condensed) end
        say('Condensed mode ' .. (cfg.condensed and 'on.' or 'off.'))

    elseif sub == 'add' then
        local secs = parse_time(args[3])
        local name = table.concat(args, ' ', 4)
        if secs == nil or secs <= 0 or name == '' then
            say('Usage: /egg add <time> <name>   e.g. /egg add 15m Goblin Tinkerer')
        else
            local ids = known_ids(name)
            local id  = (#ids == 1) and ids[1].id or nil
            if #ids > 1 then
                say(string.format('%d ids are known for %s; use the Add custom button to pick one. Started without an id.', #ids, name))
            end
            add_custom(name, secs, id)
        end

    elseif sub == 'nmdefault' then
        local secs = parse_time(args[3])
        if secs == nil or secs <= 0 then
            say('Usage: /egg nmdefault <time>   e.g. /egg nmdefault 1h30m')
        else
            set_nm_default(secs)
        end

    elseif sub == 'nmwindow' then
        local secs = parse_time(args[3])
        if secs == nil or secs <= 0 then
            say('Usage: /egg nmwindow <time>   e.g. /egg nmwindow 10m')
        else
            cfg.nm_window = secs
            for _, t in ipairs(timers) do
                if t.nm_row then t.max = t.min + secs end
            end
            save_config()
            say(string.format('NMs stay DUE for %s after their minimum (saved).', fmt(secs)))
        end

    elseif sub == 'nmset' then
        local secs = parse_time(args[3])
        local name = table.concat(args, ' ', 4)
        if secs == nil or secs <= 0 or name == '' then
            say('Usage: /egg nmset <time> <NM name>   e.g. /egg nmset 2h Leaping Lizzy')
        else
            set_nm_timer(name, secs)
        end

    elseif sub == 'nmlist' then
        local count = 0
        for id, nm in pairs(nms) do
            local secs = nm_timers[nm.name:lower()]
            say(string.format('id %d  %s  [%s]  min %s%s', id, nm.name, nm.zone,
                fmt(secs or cfg.nm_default), secs and '' or ' (default)'))
            count = count + 1
        end
        if count == 0 then
            say('No NMs saved. Kill a mob and press NM next to it.')
        end

    elseif sub == 'nmadd' then
        local id   = tonumber(args[3])
        local name = table.concat(args, ' ', 4)
        if id == nil or name == '' then
            say('Usage: /egg nmadd <mob id> <NM name>')
        else
            mark_nm(math.floor(id), name, current_zone_name(), nil)
        end

    elseif sub == 'nmremove' then
        local id = tonumber(args[3])
        if id ~= nil and nms[math.floor(id)] ~= nil then
            unmark_nm(math.floor(id))
        else
            say('No NM with that id. See /egg nmlist.')
        end

    elseif sub == 'nm' then
        local mode = args[3] and args[3]:lower() or ''
        if mode == 'on' then cfg.nm_mode = true
        elseif mode == 'off' then cfg.nm_mode = false
        else cfg.nm_mode = not cfg.nm_mode end
        apply_nm_mode()
        save_config()
        say('NM mode ' .. (cfg.nm_mode and 'on.' or 'off.'))

    elseif sub == 'ph' then
        local action = args[3] and args[3]:lower() or 'list'
        if action == 'list' then
            local count = 0
            for id, ph in pairs(placeholders) do
                say(string.format('id %d  %s  [%s]', id, ph.name, ph.zone))
                count = count + 1
            end
            if count == 0 then
                say('No placeholders saved.')
            end
        elseif action == 'add' then
            local id   = tonumber(args[4])
            local name = table.concat(args, ' ', 5)
            if id == nil or name == '' then
                say('Usage: /egg ph add <mob id> <name>')
            else
                mark_placeholder(math.floor(id), name, current_zone_name(), nil)
            end
        elseif action == 'remove' then
            local id = tonumber(args[4])
            if id ~= nil and placeholders[math.floor(id)] ~= nil then
                unmark_placeholder(math.floor(id))
            else
                say('No placeholder with that id. See /egg ph list.')
            end
        else
            say('Usage: /egg ph [list] | add <id> <name> | remove <id>')
        end

    elseif sub == 'ignore' then
        local action = args[3] and args[3]:lower() or 'list'
        if action == 'list' then
            local count = 0
            for id in pairs(ignored) do
                say(string.format('hidden: id %d', id))
                count = count + 1
            end
            if count == 0 then
                say('Nothing hidden.')
            end
        elseif action == 'clear' then
            restore_hidden()
        elseif action == 'remove' then
            local id = tonumber(args[4])
            if id ~= nil and ignored[math.floor(id)] then
                ignored[math.floor(id)] = nil
                save_config()
                say(string.format('id %d will show again.', math.floor(id)))
            else
                say('That id is not hidden. See /egg ignore list.')
            end
        else
            say('Usage: /egg ignore [list] | clear | remove <id>')
        end

    elseif sub == 'only' then
        cfg.only_known = not cfg.only_known
        save_config()
        say(cfg.only_known and 'Tracking only monsters with a timer set.' or 'Tracking every kill.')

    elseif sub == 'debug' then
        local mode = args[3] and args[3]:lower() or ''
        if mode == 'off' or (cfg.debug and mode == '') then
            cfg.debug = false
        elseif mode == 'all' then
            cfg.debug = 'all'
        else
            cfg.debug = 'defeat'
        end
        say('Debug: ' .. tostring(cfg.debug))

    elseif sub == 'reload' then
        package.loaded['ph_data'] = nil
        ph_data = require('ph_data')
        build_ph_index()
        load_config()
        say('Reloaded ph_data.lua and settings.')

    elseif sub == 'test' then
        local name = table.concat(args, ' ', 3)
        if name == '' then
            say('Usage: /egg test <name>')
        else
            add_kill(math.random(1, 2147483647), name)
        end

    else
        show_help()
    end

    in_command = false
end)

ashita.events.register('load', 'eggtimer_load', function ()
    load_config()
    if settings_migrated then
        save_config()
        say('Settings carried over from nmtimer.')
    end
    say('Loaded. Type /egg help for commands.')
end)
