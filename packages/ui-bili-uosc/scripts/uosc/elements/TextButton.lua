local Element = require('elements/Element')

---@alias TextButtonProps {label: string; tooltip?: string; anchor_id?: string; render_order?: number; observe_prop?: string; formatter?: fun(val: any): (string, boolean); on_click?: fun(); on_right_click?: fun(); on_wheel_up?: fun(); on_wheel_down?: fun()}

---@class TextButton : Element
local TextButton = class(Element)

---@param id string
---@param props TextButtonProps
function TextButton:new(id, props) return Class.new(self, id, props) --[[@as TextButton]] end
---@param id string
---@param props TextButtonProps
function TextButton:init(id, props)
	self.label = props.label or ''
	self.active = false
	self.tooltip = props.tooltip
	self.formatter = props.formatter
	self.on_click = props.on_click
	self.on_right_click = props.on_right_click
	self.on_wheel_up = props.on_wheel_up
	self.on_wheel_down = props.on_wheel_down
	self.is_hover = false
	self.hover_anim = 0
	self.font_size = 14

	Element.init(self, id, props)

	if props.observe_prop then
		self:observe_mp_property(props.observe_prop, 'native', function(_, val)
			if self.formatter then
				local new_label, is_active = self.formatter(val)
				if new_label ~= self.label or is_active ~= self.active then
					self.label = new_label
					self.active = is_active == true
					Elements:maybe('controls', 'update_dimensions')
				end
			end
			request_render()
		end)
	end
	self:on_coordinates()
end

function TextButton:get_preferred_ratio()
	local h = math.max(24, round(options.controls_size * state.scale))
	local fs = math.max(11, round(h * 0.44 * options.font_scale))
	local w = text_width(self.label, {size = fs, bold = self.active}) + round(h * 0.56)
	return clamp(1.35, w / h, 4.2)
end

function TextButton:on_coordinates()
	local height = self.by - self.ay
	self.font_size = math.max(11, round(height * 0.44 * options.font_scale))
end
function TextButton:on_options() self:on_coordinates() end

function TextButton:render()
	local visibility = self:get_visibility()
	if visibility <= 0 then return end

	local is_hover = self.proximity_raw <= 0
	self.hover_anim = step_anim(self.hover_anim, is_hover and 1 or 0, 18)
	self.click_anim = step_anim(self.click_anim or 0, 0, 16)
	if self.on_click then
		cursor:zone('primary_click', self, function()
			self.click_anim = 1
			request_render()
			mp.add_timeout(0.01, self.on_click)
		end)
	end
	if self.on_right_click then
		cursor:zone('secondary_click', self, function()
			self.click_anim = 1
			request_render()
			mp.add_timeout(0.01, self.on_right_click)
		end)
	end
	if self.on_wheel_up then
		cursor:zone('wheel_up', self, self.on_wheel_up)
	end
	if self.on_wheel_down then
		cursor:zone('wheel_down', self, self.on_wheel_down)
	end

	local ass = assdraw.ass_new()
	local bg_op = (self.active and 0.10 or 0) + (self.active and 0.10 or 0.18) * self.hover_anim
	if bg_op > 0.01 then
		ass:rect(self.ax, self.ay + 2, self.bx, self.by - 2, {
			color = self.active and (accent or fg) or fg,
			radius = state.radius,
			opacity = visibility * bg_op,
		})
	end

	if self:can_show_tooltip() and self.tooltip then
		ass:tooltip(self, self.tooltip)
	end

	local cx = round(self.ax + (self.bx - self.ax) / 2)
	local cy = round(self.ay + (self.by - self.ay) / 2)
	local txt_size = round(self.font_size * (1 + 0.06 * self.hover_anim - 0.05 * self.click_anim) * 10) / 10
	ass:txt(cx, cy, 5, self.label, {
		size = txt_size,
		color = self.active and (accent or fg) or fg,
		bold = self.active,
		border = math.max(0.7, options.text_border * 0.65) * state.scale,
		border_color = bg,
		opacity = visibility,
	})

	return ass
end

return TextButton
