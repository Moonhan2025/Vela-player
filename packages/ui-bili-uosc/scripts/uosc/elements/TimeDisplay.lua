local Element = require('elements/Element')

---@class TimeDisplay : Element
local TimeDisplay = class(Element)

---@param props? ElementProps
function TimeDisplay:new(props) return Class.new(self, props) --[[@as TimeDisplay]] end
function TimeDisplay:init(props)
	Element.init(self, 'time_display', props)
	self.font_size = 14
	self:on_coordinates()
end

function TimeDisplay:on_coordinates()
	local height = self.by - self.ay
	self.font_size = math.max(12, round(height * 0.52 * options.font_scale))
end
function TimeDisplay:on_options() self:on_coordinates() end

function TimeDisplay:render()
	local visibility = self:get_visibility()
	if visibility <= 0 or not state.time_human then return end

	local is_hover = self.proximity_raw <= 0
	cursor:zone('primary_click', self, function()
		options.destination_time = options.destination_time == 'total' and 'playtime-remaining' or 'total'
		handle_options({destination_time = options.destination_time})
	end)

	local ass = assdraw.ass_new()
	if is_hover then
		ass:rect(self.ax, self.ay, self.bx, self.by, {
			color = fg, radius = state.radius, opacity = visibility * 0.14,
		})
		if self:can_show_tooltip() then
			ass:tooltip(self, options.destination_time == 'total' and '切换为剩余时间' or '切换为总时长')
		end
	end

	local cy = round(self.ay + (self.by - self.ay) / 2)
	local pad = round(6 * state.scale)
	local border = math.max(0.7, options.text_border * 0.65) * state.scale
	local cur_opts = {
		size = self.font_size,
		color = fg,
		bold = true,
		border = border,
		border_color = bg,
		opacity = visibility,
	}
	local cur_text = state.time_human
	ass:timestamp(self.ax + pad, cy, 4, cur_text, cur_opts)

	if state.destination_time_human then
		local cur_w = timestamp_width(cur_text, cur_opts)
		local sep_x = self.ax + pad + cur_w
		local muted = 'd8d4ce' -- #ced4d8 in ASS BGR
		local sep_opts = {
			size = round(self.font_size * 0.94),
			color = muted,
			border = border,
			border_color = bg,
			opacity = visibility * 0.9,
		}
		ass:txt(sep_x, cy, 4, ' / ', sep_opts)
		local sep_w = text_width(' / ', sep_opts)
		ass:timestamp(sep_x + sep_w, cy, 4, state.destination_time_human, sep_opts)
	end

	return ass
end

return TimeDisplay
