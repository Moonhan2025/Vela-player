local Element = require('elements/Element')

---@class VolumeButton : Element
local VolumeButton = class(Element)

---@param id string
---@param props? ElementProps
function VolumeButton:new(id, props) return Class.new(self, id, props) --[[@as VolumeButton]] end
function VolumeButton:init(id, props)
	Element.init(self, id, props)
	self.popup_open = false
	self.popup_anim = 0
	self.hover_anim = 0
	self.dragging = false
	self.font_size = 16
	self:on_coordinates()
end

function VolumeButton:on_coordinates()
	local h = self.by - self.ay
	self.font_size = round(h * 0.7)
end
function VolumeButton:on_options() self:on_coordinates() end

function VolumeButton:get_popup_rect()
	local w = math.max(34, round((self.bx - self.ax) * 1.15))
	local h = round(w * 3.9)
	local cx = round((self.ax + self.bx) / 2)
	local ax = round(cx - w / 2)
	local bx = ax + w
	local top_ref = Elements:v('timeline', 'ay') or self.ay
	local by = math.min(self.ay, top_ref) - round(8 * state.scale)
	local ay = by - h
	return {ax = ax, ay = ay, bx = bx, by = by}
end

function VolumeButton:set_volume(vol)
	local step = options.volume_step or 1
	vol = round(vol / step) * step
	vol = clamp(0, vol, state.volume_max or 100)
	if state.volume ~= vol then
		mp.commandv('set', 'volume', vol)
	end
end

function VolumeButton:set_from_cursor(rect)
	local pad = round(12 * state.scale)
	local track_ay = rect.ay + round(30 * state.scale)
	local track_by = rect.by - pad
	local denom = math.max(1, track_by - track_ay)
	local frac = clamp(0, (track_by - cursor.y) / denom, 1)
	self:set_volume(frac * (state.volume_max or 100))
end

function VolumeButton:on_global_mouse_move()
	if self.dragging then
		self:set_from_cursor(self:get_popup_rect())
		request_render()
	end
end

function VolumeButton:on_global_mouse_leave()
	self.dragging = false
	self.popup_open = false
end

function VolumeButton:render()
	local visibility = self:get_visibility()
	if visibility <= 0 then
		self.popup_open = false
		self.dragging = false
		return
	end

	local popup_rect = self:get_popup_rect()
	local btn_hover = self.proximity_raw <= 0
	local bridge_rect = {
		ax = math.min(self.ax, popup_rect.ax),
		ay = popup_rect.ay,
		bx = math.max(self.bx, popup_rect.bx),
		by = self.by,
	}
	local in_zone = get_point_to_rectangle_proximity(cursor, bridge_rect) <= 0
	self.popup_open = self.dragging or btn_hover or (self.popup_open and in_zone)
	self.hover_anim = step_anim(self.hover_anim, btn_hover and 1 or 0, 18)
	self.popup_anim = step_anim(self.popup_anim, (self.popup_open and state.has_audio) and 1 or 0, 16)

	-- Button interactions
	cursor:zone('primary_click', self, function() mp.commandv('cycle', 'mute') end)
	cursor:zone('secondary_click', self, function()
		mp.set_property_native('mute', false)
		mp.set_property_native('volume', 100)
	end)
	cursor:zone('wheel_up', self, function() self:set_volume((state.volume or 0) + 5) end)
	cursor:zone('wheel_down', self, function() self:set_volume((state.volume or 0) - 5) end)

	local ass = assdraw.ass_new()
	if self.hover_anim > 0.01 then
		ass:rect(self.ax, self.ay, self.bx, self.by, {
			color = fg, radius = state.radius, opacity = visibility * 0.16 * self.hover_anim,
		})
	end

	-- Icon
	local icon_name = 'volume_up'
	if state.mute then
		icon_name = 'volume_off'
	elseif (state.volume or 0) <= 0 then
		icon_name = 'volume_mute'
	elseif (state.volume or 0) <= 50 then
		icon_name = 'volume_down'
	end
	local cx, cy = round((self.ax + self.bx) / 2), round((self.ay + self.by) / 2)
	local icon_size = round(self.font_size * (1 + 0.13 * self.hover_anim) * 10) / 10
	ass:icon(cx, cy, icon_size, icon_name, {
		color = state.mute and (accent or fg) or fg,
		border = options.text_border * state.scale,
		border_color = bg,
		opacity = visibility,
	})

	-- Popup vertical slider (smooth slide-up + fade)
	if self.popup_anim > 0.01 and state.has_audio then
		local slide_y = round((1 - self.popup_anim) * 8 * state.scale)
		local p_vis = visibility * self.popup_anim
		local p_rect = {ax = popup_rect.ax, ay = popup_rect.ay + slide_y, bx = popup_rect.bx, by = popup_rect.by + slide_y}
		cursor:zone('primary_down', p_rect, function()
			self.dragging = true
			self:set_from_cursor(popup_rect)
			cursor:once('primary_up', function() self.dragging = false end)
		end)
		cursor:zone('wheel_up', p_rect, function() self:set_volume((state.volume or 0) + 5) end)
		cursor:zone('wheel_down', p_rect, function() self:set_volume((state.volume or 0) - 5) end)

		ass:rect(p_rect.ax, p_rect.ay, p_rect.bx, p_rect.by, {
			color = bg,
			radius = state.radius,
			opacity = p_vis * 0.92,
			border = 1,
			border_color = fg,
		})

		local vol_num = round(state.volume or 0)
		local text_fs = math.max(10, round((p_rect.bx - p_rect.ax) * 0.32))
		ass:txt(cx, p_rect.ay + round(12 * state.scale), 5, tostring(vol_num), {
			size = text_fs,
			color = fg,
			opacity = p_vis,
		})

		local pad = round(12 * state.scale)
		local track_ay = p_rect.ay + round(30 * state.scale)
		local track_by = p_rect.by - pad
		local track_w = math.max(3, round(4 * state.scale))
		local tax, tbx = round(cx - track_w / 2), round(cx + track_w / 2)
		local tr = math.max(1, math.floor(track_w / 2))

		ass:rect(tax, track_ay, tbx, track_by, {color = fg, opacity = p_vis * 0.25, radius = tr})

		local max_v = math.max(1, state.volume_max or 100)
		local frac = clamp(0, (state.volume or 0) / max_v, 1)
		local fill_y = round(track_by - (track_by - track_ay) * frac)
		if track_by > fill_y then
			ass:rect(tax, fill_y, tbx, track_by, {
				color = state.mute and fg or (accent or fg),
				opacity = p_vis * (state.mute and 0.4 or 0.95),
				radius = tr,
			})
		end
		local dot_r = round(5 * state.scale)
		ass:circle(cx, clamp(track_ay, fill_y, track_by), dot_r, {
			color = state.mute and fg or (accent or fg),
			border = round(1.5 * state.scale),
			border_color = fg,
			opacity = p_vis,
		})
	end

	return ass
end

return VolumeButton
