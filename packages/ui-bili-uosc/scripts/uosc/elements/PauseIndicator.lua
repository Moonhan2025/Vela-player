local Element = require('elements/Element')

---@class PauseIndicator : Element
local PauseIndicator = class(Element)

function PauseIndicator:new() return Class.new(self) --[[@as PauseIndicator]] end
function PauseIndicator:init()
	Element.init(self, 'pause_indicator', {render_order = 3})
	self.ignores_curtain = true
	self.paused = state.pause
	self.opacity = 0
	self.fadeout = false
	self:init_options()
end

function PauseIndicator:init_options()
	self.base_icon_opacity = config.opacity.pause_indicator or (options.pause_indicator == 'flash' and 1) or 0.8
	self.type = options.pause_indicator
	if options.timeline_position == 'above_controls' then
		self:decide()
	else
		self:on_prop_pause()
	end
end

function PauseIndicator:flash()
	-- Can't wait for pause property event listener to set this, because when this is used inside a binding like:
	-- cycle pause; script-binding uosc/flash-pause-indicator
	-- The pause event is not fired fast enough, and indicator starts rendering with old icon.
	self.paused = mp.get_property_native('pause')
	self.fadeout, self.opacity = false, 1
	self:tween_property('opacity', 1, 0, 300)
end

-- Decides whether static indicator should be visible or not.
function PauseIndicator:decide()
	self.paused = mp.get_property_native('pause') -- see flash() for why this line is necessary
	local is_bili = options.timeline_position == 'above_controls'
	self.fadeout = (not is_bili) and self.paused
	if is_bili then
		self:tween_property('opacity', self.opacity or 0, self.paused and 1 or 0, 180)
	else
		self.opacity = self.paused and 1 or 0
		request_render()
	end

	-- Workaround for an mpv race condition bug during pause on windows builds, which causes osd updates to be ignored.
	-- .03 was still loosing renders, .04 was fine, but to be safe I added 10ms more
	mp.add_timeout(.05, function() osd:update() end)
end

function PauseIndicator:on_prop_pause()
	if Elements:v('timeline', 'pressed') then return end
	if options.timeline_position == 'above_controls' then
		self:decide()
		return
	end
	if options.pause_indicator == 'flash' then
		if self.paused ~= state.pause then self:flash() end
	elseif options.pause_indicator == 'static' then
		self:decide()
	end
end

function PauseIndicator:on_options()
	self:init_options()
	if self.type == 'flash' and options.timeline_position ~= 'above_controls' then self.opacity = 0 end
end

function PauseIndicator:render()
	if self.opacity == 0 then return end

	local ass = assdraw.ass_new()

	if options.timeline_position == 'above_controls' then
		if self.opacity <= 0.01 then return end

		local scale = state.scale or 1
		local tv_w = round(50 * scale)
		local tv_h = round(38 * scale)
		local tv_r = round(9 * scale)
		local ant_h = round(8 * scale)
		local wb = Elements:v('window_border', 'size', 0)
		local margin_x = round(28 * scale) + wb
		local controls_ay = Elements:v('timeline', 'ay') or Elements:v('controls', 'ay') or (display.height - wb)
		local base_bottom = display.height - round(74 * scale) - wb
		local by = math.min(base_bottom, controls_ay - round(16 * scale))
		local bx = display.width - margin_x
		local ax, ay = bx - tv_w, by - tv_h

		local hitbox = {ax = ax - 4, ay = ay - ant_h - 4, bx = bx + 4, by = by + 4}
		cursor:zone('primary_click', hitbox, function()
			mp.command('cycle pause')
		end)

		local op = self.base_icon_opacity * self.opacity * 0.92
		local border_w = math.max(1, round(1.2 * scale))

		-- Two cute angled TV antennas
		local cx = (ax + bx) / 2
		local ant_dx = round(tv_w * 0.16)
		local ant_tip_dx = round(tv_w * 0.28)
		local ant_thick = math.max(2, round(3.0 * scale))
		local function draw_antenna(x1, y1, x2, y2)
			local dx, dy = x2 - x1, y2 - y1
			local len = math.sqrt(dx * dx + dy * dy)
			if len <= 0 then return end
			local nx, ny = -dy / len * (ant_thick / 2), dx / len * (ant_thick / 2)
			ass:new_event()
			ass:append(string.format(
				'{\\pos(0,0)\\rDefault\\an7\\blur0\\bord%f\\1c&H%s\\3c&H%s\\1a&H%X&\\3a&H%X&}',
				border_w, fg, bg, opacity_to_alpha(op), opacity_to_alpha(op * 0.45)
			))
			ass:draw_start()
			ass:move_to(x1 + nx, y1 + ny)
			ass:line_to(x2 + nx, y2 + ny)
			ass:line_to(x2 - nx, y2 - ny)
			ass:line_to(x1 - nx, y1 - ny)
			ass:draw_stop()
		end
		draw_antenna(cx - ant_dx, ay + 1, cx - ant_tip_dx, ay - ant_h)
		draw_antenna(cx + ant_dx, ay + 1, cx + ant_tip_dx, ay - ant_h)

		-- Rounded white TV body
		ass:rect(ax, ay, bx, by, {
			color = fg,
			radius = tv_r,
			opacity = op,
			border = border_w,
			border_color = bg,
		})

		-- Dark play triangle inside the TV
		local cy = (ay + by) / 2
		local tri_h = round(tv_h * 0.44)
		local tri_w = round(tri_h * 0.86)
		local tx1 = round(cx - tri_w * 0.42)
		local tx2 = round(cx + tri_w * 0.58)
		ass:new_event()
		ass:append(string.format(
			'{\\pos(0,0)\\rDefault\\an7\\blur0\\bord0\\1c&H%s\\1a&H%X&}',
			bg, opacity_to_alpha(0.88 * self.opacity)
		))
		ass:draw_start()
		ass:move_to(tx1, cy - tri_h / 2)
		ass:line_to(tx2, cy)
		ass:line_to(tx1, cy + tri_h / 2)
		ass:draw_stop()

		return ass
	end

	-- Background fadeout
	if self.fadeout then
		ass:rect(0, 0, display.width, display.height, {color = bg, opacity = self.opacity * 0.3})
	end

	-- Icon
	local size = round(math.min(display.width, display.height) * (self.fadeout and 0.20 or 0.15))
	size = size + size * (1 - self.opacity)

	if self.paused then
		ass:icon(display.width / 2, display.height / 2, size, 'pause',
			{border = 1, opacity = self.base_icon_opacity * self.opacity}
		)
	else
		ass:icon(display.width / 2, display.height / 2, size * 1.2, 'play_arrow',
			{border = 1, opacity = self.base_icon_opacity * self.opacity}
		)
	end

	return ass
end

return PauseIndicator
