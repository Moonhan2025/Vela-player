-- uosc floating menu for AnimeJaNai slot switching & quick playback actions.
local mp = require 'mp'
local utils = require 'mp.utils'

local stats_path = mp.command_native({'expand-path', '~~/../animejanai/currentanimejanai.log'})

local function active_profile()
    local f = io.open(stats_path, 'r')
    if not f then return '' end
    local line = f:read('*l') or ''
    f:close()
    return (line:match('^Upscale Profile:%s*(.-)%s*$') or ''):lower()
end

local slots = {
    { slot = 2,    key = 'Ctrl+2',  short = 'V2 Compact', title = 'SVFI V2 Compact 2x（纯画质主力）', match = '2. svfi v2 compact 2x' },
    { slot = 3,    key = 'Ctrl+3',  short = 'V3.1Sharp1', title = 'V3.1Sharp1 Balanced（锐利画质对比）', match = '3. v3.1sharp1 balanced' },
    { slot = 1,    key = 'Shift+1', short = 'RIFE 2x',    title = 'HD 超分 + RIFE 2x 补帧（48fps）', match = '1. hd upscale + rife 2x' },
    { slot = 1001, key = 'Ctrl+1',  short = 'Quality',    title = '内置 Quality（V3.1 SPAN）',         match = 'quality' },
    { slot = 1002, key = 'Shift+2', short = 'Balanced',   title = '内置 Balanced（默认省电）',         match = 'balanced' },
    { slot = 1003, key = 'Shift+3', short = 'Perf',       title = '内置 Performance（超轻量）',        match = 'performance' },
    { slot = 0,    key = 'Ctrl+0',  short = '原画',       title = '关闭超分（原画直通）',             match = 'off' },
}

local function sync_aji_label(slot_hint)
    if slot_hint ~= nil then
        for _, s in ipairs(slots) do
            if tostring(s.slot) == tostring(slot_hint) then
                mp.set_property('user-data/aji/profile', s.short)
                break
            end
        end
    end
    local cur = active_profile()
    for _, s in ipairs(slots) do
        if cur == s.match then
            mp.set_property('user-data/aji/profile', s.short)
            return
        end
    end
    if cur ~= '' then
        mp.set_property('user-data/aji/profile', cur:gsub('^%d+%.%s*', ''))
    end
end

mp.register_event('file-loaded', function()
    mp.add_timeout(0.35, function() sync_aji_label() end)
end)
mp.register_script_message('aji-slot', function(slot)
    sync_aji_label(slot)
    mp.add_timeout(0.35, function() sync_aji_label() end)
end)
sync_aji_label()

local function open_aji_menu()
    local cur = active_profile()
    local items = {}
    for _, s in ipairs(slots) do
        local is_cur = (cur == s.match)
        items[#items + 1] = {
            title = (is_cur and '● ' or '○ ') .. s.title,
            hint = s.key,
            active = is_cur,
            value = { 'script-message', 'aji-slot', tostring(s.slot) },
        }
    end
    items[#items + 1] = {
        title = '切换右上角超分统计详情',
        hint = 'Ctrl+J',
        value = { 'script-binding', 'show_animejanai_stats' },
    }
    items[#items + 1] = {
        title = '打开 AnimeJaNai Manager',
        hint = 'Ctrl+E',
        value = { 'script-message', 'animejanai-manager' },
    }

    local props = {
        type = 'aji_slots_menu',
        title = 'AnimeJaNai 超分与补帧档位',
        items = items,
    }
    mp.commandv('script-message-to', 'uosc', 'open-menu', utils.format_json(props))
end

mp.register_script_message('open_aji_menu', open_aji_menu)
