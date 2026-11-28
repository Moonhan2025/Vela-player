-- Automatically disables video-sync=display-resample & interpolation when a RIFE
-- frame-interpolation slot is active, and restores them for non-RIFE slots.
-- Keeps 24fps upscaling smooth on 160Hz displays while preventing output frame
-- drops and A/V desync under heavy RIFE + 4K upscaling load.

local mp = require 'mp'
local msg = require 'mp.msg'

local conf_path = mp.command_native({
    'expand-path', '~~/../animejanai/animejanai.conf'
})

local function parse_conf_rife()
    local rife_slots = {}
    local default_slot = 1002
    local f = io.open(conf_path, 'r')
    if not f then
        return rife_slots, default_slot
    end
    local section
    for line in f:lines() do
        line = line:gsub('\r$', '')
        local sec = line:match('^%[(.-)%]$')
        if sec then
            section = sec
        elseif section == 'global' then
            local d = line:match('^default_slot=(-?%d+)')
            if d then
                default_slot = tonumber(d)
            end
        elseif section then
            local slot_num = tonumber(section:match('^slot_(%d+)$'))
            if slot_num then
                local val = line:match('^chain_%d+_rife=(.+)$')
                if val then
                    val = val:match('^%s*(.-)%s*$'):lower()
                    if val == 'yes' or val == 'true' then
                        rife_slots[slot_num] = true
                    end
                end
            end
        end
    end
    f:close()
    return rife_slots, default_slot
end

local last_mode = nil

local function apply_sync_for_slot(slot_arg)
    local slot = tonumber(slot_arg)
    if not slot then
        return
    end
    local rife_slots = parse_conf_rife()
    local is_rife = rife_slots[slot] == true
    local target_mode = is_rife and 'rife' or 'normal'
    if target_mode == last_mode then
        return
    end
    last_mode = target_mode

    if is_rife then
        mp.set_property('video-sync', 'audio')
        mp.set_property('interpolation', 'no')
        msg.info(string.format('slot %d uses RIFE -> video-sync=audio, interpolation=no', slot))
    else
        mp.set_property('video-sync', 'display-resample')
        mp.set_property('interpolation', 'yes')
        mp.set_property('tscale', 'oversample')
        msg.info(string.format('slot %d has no RIFE -> video-sync=display-resample, interpolation=yes', slot))
    end
end

local _, initial_slot = parse_conf_rife()
apply_sync_for_slot(initial_slot)

mp.register_script_message('aji-slot', function(slot)
    apply_sync_for_slot(slot)
end)

mp.observe_property('vf', 'native', function(_, vf)
    if type(vf) == 'table' and #vf == 0 then
        apply_sync_for_slot(0)
    end
end)
