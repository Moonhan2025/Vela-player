-- modified from https://github.com/rkscv/danmaku/blob/main/danmaku.lua
local msg = require('mp.msg')
local utils = require("mp.utils")
local unpack = unpack or table.unpack

local osd_width, osd_height, pause = 0, 0, true
local time_pos_observer_active = false
local overlay_low = mp.create_osd_overlay('ass-events')
local overlay_high = mp.create_osd_overlay('ass-events')

local function realtime_position_text(event, pos, displayarea)
    if not event.move then
        local _, current_y = unpack(event.pos)
        if not current_y or tonumber(current_y) > displayarea then return end
        if event.style ~= "SP" and event.style ~= "MSG" then
            return string.format("{\\an8}%s", event.text)
        else
            return string.format("{\\an7}%s", event.text)
        end
    end

    local x1, y1, x2, y2 = unpack(event.move)
    -- 计算移动的时间范围
    local duration = event.end_time - event.start_time  --mean: options.scrolltime
    local progress = (pos - event.start_time) / duration  -- 移动进度 [0, 1]

    -- 计算当前坐标
    local current_x = tonumber(x1 + (x2 - x1) * progress)
    local current_y = tonumber(y1 + (y2 - y1) * progress)

    -- 移除 \move 标签并应用当前坐标
    local clean_text = event.text:gsub("\\move%(.-%)", "")
    if current_y > displayarea then return end
    if event.style ~= "SP" and event.style ~= "MSG" then
        return string.format("{\\pos(%.1f,%.1f)\\an8}%s", current_x, current_y, clean_text)
    else
        return string.format("{\\pos(%.1f,%.1f)\\an7}%s", current_x, current_y, clean_text)
    end
end

function render(pos_arg)
    if COMMENTS == nil then return end

    local pos, err
    if pos_arg == nil then
        pos, err = mp.get_property_number('time-pos')
        if err ~= nil then
            return msg.error(err)
        end
    else
        pos = pos_arg
    end

    if not pos then
        overlay_low:remove()
        overlay_high:remove()
        return
    end

    local fontname = options.fontname
    local fontsize = options.fontsize
    local opacity = tonumber(options.opacity)
    local alpha = string.format("%02X", (1 - (opacity or 0)) * 255)

    local width, height = 1920, 1080
    local ratio = osd_width / osd_height
    if width / height < ratio then
        height = width / ratio
        fontsize = options.fontsize - ratio * 2
    end

    local ass_events_low = {}
    local ass_events_high = {}
    local max_display = math.max(options.scrolltime, options.fixtime)
    local window_start = pos - max_display

    -- 跳过已结束的弹幕
    local lo = binary_search(COMMENTS, window_start, function(item) return item.start_time end)

    local re_entity = "&#%d+;"
    local re_fs = "\\fs(%d+)"
    local ass_prefix = string.format("{\\rDefault\\fn%s\\fs%d\\c&HFFFFFF&\\alpha&H%s\\bord%s\\shad%s\\b%s\\q2}",
        fontname, fontsize, alpha, options.outline, options.shadow, options.bold and "1" or "0")

    for i = lo, #COMMENTS do
        local event = COMMENTS[i]
        if not event then break end

        if event.start_time > pos then break end  -- 后续弹幕提前退出
        if event.end_time >= pos then
            local text = realtime_position_text(event, pos, height * options.displayarea)
            if text then
                text = text:gsub(re_entity, "")
            end

            if text and text:match(re_fs) then
                text = text:gsub(re_fs, function(size)
                    local n = tonumber(size) or 0
                    return string.format("\\fs%d", math.floor(n * 1.5))
                end)
            end

            -- 构建 ASS 字符串
            local event_font_prefix = ""
            if event.font_size then
                local configured_size = tonumber(options.fontsize) or fontsize
                local adjusted_size = math.max(1, math.floor(event.font_size + fontsize - configured_size))
                event_font_prefix = string.format("{\\fs%d}", adjusted_size)
            end
            local ass_text = text and (ass_prefix .. event_font_prefix .. text)
            if ass_text then
                if event.layer == nil or tonumber(event.layer) == 0 then
                    table.insert(ass_events_low, ass_text)
                else
                    table.insert(ass_events_high, ass_text)
                end
            end
        end
    end

    -- 写入低层（滚动）和高层（顶/底）overlay，并设置 z 值以控制堆叠
    overlay_low.res_x = width
    overlay_low.res_y = height
    overlay_low.z = 0
    overlay_low.data = table.concat(ass_events_low, '\n')
    overlay_low:update()

    overlay_high.res_x = width
    overlay_high.res_y = height
    overlay_high.z = 1
    overlay_high.data = table.concat(ass_events_high, '\n')
    overlay_high:update()
end

local anchor_pos, anchor_wall = nil, 0

local smooth_timer = mp.add_periodic_timer(1 / 120, function()
    if COMMENTS == nil or not ENABLED or pause or not anchor_pos then
        return
    end
    if mp.get_property_bool('core-idle', false) then
        return
    end
    local speed = mp.get_property_number('speed', 1)
    local dt = math.min(math.max(mp.get_time() - anchor_wall, 0), 0.12)
    render(anchor_pos + dt * speed)
end, true)

local function time_pos_callback(_, time_pos)
    if time_pos then
        anchor_pos = time_pos
        anchor_wall = mp.get_time()
        render(time_pos)
    else
        anchor_pos = nil
        overlay_low:remove()
        overlay_high:remove()
    end
end

local function start_time_observer()
    if not time_pos_observer_active then
        anchor_pos = mp.get_property_number('time-pos')
        anchor_wall = mp.get_time()
        mp.observe_property('time-pos', 'number', time_pos_callback)
        smooth_timer:resume()
        time_pos_observer_active = true
    end
end

local function stop_time_observer()
    if time_pos_observer_active then
        mp.unobserve_property(time_pos_callback)
        smooth_timer:kill()
        anchor_pos = nil
        time_pos_observer_active = false
    end
end

function render_danmaku(from_menu, no_osd)
    if ENABLED and (from_menu or get_danmaku_visibility()) then
        if not no_osd then
            show_loaded(true)
        end
        toggle_danmaku_switch("on")
        show_danmaku_func()
    else
        show_message("")
        hide_danmaku_func()
    end
end

local function filter_state(label, name)
    local filters = mp.get_property_native("vf")
    for _, filter in pairs(filters) do
        if filter.label == label or filter.name == name
        or filter.params[name] ~= nil then
            return true
        end
    end
    return false
end

function show_danmaku_func()
    mp.set_property_bool(HAS_DANMAKU, true)
    set_danmaku_visibility(true)
    render()
    if not pause then
        start_time_observer()
    end
    if options.vf_fps then
        local display_fps = mp.get_property_number('display-fps')
        local video_fps = mp.get_property_number('estimated-vf-fps')
        if (display_fps and display_fps < 58) or (video_fps and video_fps > 58) then
            return
        end
        if not filter_state("danmaku", "fps") then
            mp.commandv("vf", "append", string.format("@danmaku:fps=fps=%s", options.fps))
        end
    end
end

function hide_danmaku_func()
    stop_time_observer()
    mp.set_property_bool(HAS_DANMAKU, false)
    set_danmaku_visibility(false)
    overlay_low:remove()
    overlay_high:remove()
    if filter_state("danmaku") then
        mp.commandv("vf", "remove", "@danmaku")
    end
end

local message_overlay = mp.create_osd_overlay('ass-events')
local toast_timer = nil
local toast_state = nil

local function utf8_estimate_width(str, fs)
    local w = 0
    local i = 1
    local len = #str
    while i <= len do
        local b = string.byte(str, i)
        if b < 0x80 then
            w = w + fs * 0.54
            i = i + 1
        elseif b < 0xE0 then
            w = w + fs * 0.85
            i = i + 2
        elseif b < 0xF0 then
            w = w + fs * 1.02
            i = i + 3
        else
            w = w + fs * 1.05
            i = i + 4
        end
    end
    return w
end

local function ass_escape_toast(str)
    return (str:gsub("\\", "\\\\"):gsub("{", "\\{"):gsub("}", "\\}"))
end

local function rounded_rect_draw(x1, y1, x2, y2, r)
    local c = r * 0.55228475
    return string.format(
        "m %.1f %.1f l %.1f %.1f b %.1f %.1f %.1f %.1f %.1f %.1f l %.1f %.1f b %.1f %.1f %.1f %.1f %.1f %.1f l %.1f %.1f b %.1f %.1f %.1f %.1f %.1f %.1f l %.1f %.1f b %.1f %.1f %.1f %.1f %.1f %.1f",
        x1 + r, y1,
        x2 - r, y1,
        x2 - r + c, y1, x2, y1 + r - c, x2, y1 + r,
        x2, y2 - r,
        x2, y2 - r + c, x2 - r + c, y2, x2 - r, y2,
        x1 + r, y2,
        x1 + r - c, y2, x1, y2 - r + c, x1, y2 - r,
        x1, y1 + r,
        x1, y1 + r - c, x1 + r - c, y1, x1 + r, y1
    )
end

local function render_toast_frame()
    if not toast_state then return end
    local now = mp.get_time()
    local elapsed = now - toast_state.start_time
    local in_dur = 0.24
    local hold_dur = toast_state.hold_dur
    local out_dur = 0.20
    local total_dur = in_dur + hold_dur + out_dur

    if elapsed >= total_dur then
        if toast_timer then toast_timer:kill() end
        toast_state = nil
        message_overlay:remove()
        return
    end

    local progress_x, alpha_factor = 1, 1
    if elapsed < in_dur then
        local p = elapsed / in_dur
        progress_x = 1 - (1 - p) ^ 3
        alpha_factor = math.min(1, p * 1.4)
    elseif elapsed > in_dur + hold_dur then
        local p = (elapsed - in_dur - hold_dur) / out_dur
        progress_x = 1 - (p ^ 2.2)
        alpha_factor = math.max(0, 1 - p)
    end

    local W, H = 1920, 1080
    if osd_width > 0 and osd_height > 0 then
        local ratio = osd_width / osd_height
        if W / H < ratio then
            H = W / ratio
        end
    end

    local card_w = toast_state.card_w
    local card_h = toast_state.card_h
    local target_x = 28
    local hidden_x = -card_w - 24
    local cur_x = hidden_x + (target_x - hidden_x) * progress_x
    local cur_y = 84

    local bg_alpha = string.format("%02X", math.floor(255 * (1 - 0.64 * alpha_factor)))
    local bd_alpha = string.format("%02X", math.floor(255 * (1 - 0.45 * alpha_factor)))
    local fg_alpha = string.format("%02X", math.floor(255 * (1 - 0.90 * alpha_factor)))
    local sub_alpha = string.format("%02X", math.floor(255 * (1 - 0.78 * alpha_factor)))
    local accent = toast_state.accent

    local events = {}
    -- Card background
    events[#events + 1] = string.format(
        "{\\rDefault\\an7\\pos(0,0)\\bord1\\shad0\\1c&H1C1918&\\3c&H3D3632&\\1a&H%s&\\3a&H%s&\\p1}%s{\\p0}",
        bg_alpha, bd_alpha,
        rounded_rect_draw(cur_x, cur_y, cur_x + card_w, cur_y + card_h, 12)
    )
    -- Left accent pill bar
    local bar_x1 = cur_x + 12
    local bar_y1 = cur_y + 13
    local bar_x2 = bar_x1 + 5
    local bar_y2 = cur_y + card_h - 13
    events[#events + 1] = string.format(
        "{\\rDefault\\an7\\pos(0,0)\\bord0\\shad0\\1c&H%s&\\1a&H%s&\\p1}%s{\\p0}",
        accent, fg_alpha,
        rounded_rect_draw(bar_x1, bar_y1, bar_x2, bar_y2, 2.5)
    )

    -- Text lines
    local text_x = cur_x + 28
    local line_y = cur_y + 13
    local fontname = options.fontname or "Microsoft YaHei"
    for idx, line in ipairs(toast_state.lines) do
        local is_first = (idx == 1)
        local fs = is_first and 23 or 19
        local col = is_first and "FFFFFF" or "DCE0E8"
        local alp = is_first and fg_alpha or sub_alpha
        local b = is_first and "1" or "0"
        events[#events + 1] = string.format(
            "{\\rDefault\\an7\\pos(%.1f,%.1f)\\fn%s\\fs%d\\b%s\\bord0\\shad0\\1c&H%s&\\1a&H%s&}%s",
            text_x, line_y, fontname, fs, b, col, alp, ass_escape_toast(line)
        )
        line_y = line_y + (is_first and 29 or 25)
    end

    message_overlay.res_x = W
    message_overlay.res_y = H
    message_overlay.z = 5
    message_overlay.data = table.concat(events, "\n")
    message_overlay:update()
end

function show_message(text, time)
    if toast_timer then
        toast_timer:kill()
        toast_timer = nil
    end
    if not text or text == "" then
        toast_state = nil
        message_overlay:remove()
        return
    end

    local normalized = tostring(text):gsub("\\N", "\n")
    local lines = {}
    for line in normalized:gmatch("([^\r\n]+)") do
        local trimmed = line:match("^%s*(.-)%s*$")
        if trimmed ~= "" then
            lines[#lines + 1] = trimmed
        end
    end
    if #lines == 0 then
        toast_state = nil
        message_overlay:remove()
        return
    end

    local max_w = 0
    local total_text_h = 0
    for idx, line in ipairs(lines) do
        local fs = (idx == 1) and 23 or 19
        local w = utf8_estimate_width(line, fs)
        if w > max_w then max_w = w end
        total_text_h = total_text_h + ((idx == 1) and 29 or 25)
    end

    local accent = "9972FB" -- Bilibili Pink (#fb7299 in BGR)
    if normalized:find("失败") or normalized:find("错误") or normalized:find("无数据") or normalized:find("为空") or normalized:find("无效") then
        accent = "6E61FF" -- Error red (#ff616e in BGR)
    elseif normalized:find("成功") or normalized:find("已发送") then
        accent = "75E0A5" -- Success green (#a5e075 in BGR)
    end

    toast_state = {
        lines = lines,
        card_w = math.max(220, math.min(760, math.ceil(max_w + 52))),
        card_h = math.max(52, total_text_h + 22),
        hold_dur = time or 3,
        start_time = mp.get_time(),
        accent = accent,
    }

    render_toast_frame()
    toast_timer = mp.add_periodic_timer(1 / 60, render_toast_frame)
end

mp.observe_property('osd-width', 'number', function(_, value) osd_width = value or osd_width end)
mp.observe_property('osd-height', 'number', function(_, value) osd_height = value or osd_height end)
mp.observe_property('pause', 'bool', function(_, value)
    if value ~= nil then
        pause = value
    end
    if ENABLED then
        if pause then
            stop_time_observer()
        elseif COMMENTS ~= nil then
            start_time_observer()
        end
    end
end)

mp.register_event('playback-restart', function(event)
    if event.error then
        return msg.error(event.error)
    end
    if ENABLED and COMMENTS ~= nil then
        render()
    end
end)

mp.add_hook("on_unload", 50, function()
    FALLBACK_TRIGGER, COMMENTS, DELAY = false, nil, 0
    stop_time_observer()
    overlay_low:remove()
    overlay_high:remove()
    mp.set_property_native(DELAY_PROPERTY, 0)
    if filter_state("danmaku") then
        mp.commandv("vf", "remove", "@danmaku")
    end

    local files_to_remove = {
        file1 = utils.join_path(DANMAKU_PATH, "temp-" .. PID .. ".mp4"),
    }

    if options.save_danmaku then
        save_danmaku(true)
    end

    for _, file in pairs(files_to_remove) do
        if file_exists(file) then
            os.remove(file)
        end
    end

    DANMAKU = {sources = {}, count = 1}
    mp.set_property_native(DANMAKU_COUNT, 0)
    mp.set_property_bool(HAS_DANMAKU, false)
    mp.commandv("script-message-to", "uosc", "set-heatmap", "")
end)
