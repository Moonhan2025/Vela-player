local Element = require('elements/Element')

---@class DanmakuPill : Element
local DanmakuPill = class(Element)

---@param props? ElementProps
function DanmakuPill:new(props) return Class.new(self, props) --[[@as DanmakuPill]] end
function DanmakuPill:init(props)
	Element.init(self, 'danmaku_pill', props)
	self.font_size = 13
	self.hover_anim = 0
	self.danmaku_count = 0
	self.danmaku_on = false
	self:observe_mp_property('user-data/uosc_danmaku/danmaku-count', 'native', function(_, val)
		self.danmaku_count = tonumber(val) or 0
		request_render()
	end)
	self:observe_mp_property('user-data/uosc_danmaku/danmaku-switch-on', 'native', function(_, val)
		self.danmaku_on = val == true
		request_render()
	end)
	self:on_coordinates()
end

function DanmakuPill:on_coordinates()
	local height = self.by - self.ay
	self.font_size = math.max(10, round(height * 0.42 * options.font_scale))
end
function DanmakuPill:on_options() self:on_coordinates() end

function DanmakuPill:render()
	local visibility = self:get_visibility()
	if visibility <= 0 then return end

	local width = self.bx - self.ax
	local height = self.by - self.ay
	if width < 40 or height <= 0 then return end

	local is_hover = self.proximity_raw <= 0
	self.hover_anim = step_anim(self.hover_anim, is_hover and 1 or 0, 18)
	cursor:zone('primary_click', self, function()
		mp.command('script-message open_send_danmaku_menu')
	end)
	cursor:zone('secondary_click', self, function()
		mp.command('script-message open_search_danmaku_menu')
	end)

	local ass = assdraw.ass_new()
	local pad_y = math.max(2, round(height * 0.08))
	local ax, ay, bx, by = self.ax, self.ay + pad_y, self.bx, self.by - pad_y
	local pill_h = by - ay
	local pill_r = math.max(4, math.floor(pill_h * 0.48))

	-- Frosted capsule background
	ass:rect(ax, ay, bx, by, {
		color = fg,
		radius = pill_r,
		opacity = visibility * (0.07 + 0.07 * self.hover_anim),
		border = 1,
		border_color = fg,
	})

	-- Right pink action button inside capsule
	local btn_w = math.min(round(pill_h * 1.95), math.floor(width * 0.34))
	local btn_ax = bx - btn_w - 1
	if btn_w >= 28 then
		ass:rect(btn_ax, ay + 1, bx - 1, by - 1, {
			color = accent or fg,
			radius = math.max(3, pill_r - 1),
			opacity = visibility * (0.62 + 0.22 * self.hover_anim),
		})
		ass:txt(btn_ax + btn_w / 2, ay + pill_h / 2, 5, '发送', {
			size = self.font_size,
			color = fg,
			bold = true,
			opacity = visibility,
		})
	else
		btn_ax = bx
	end

	-- Edit icon + Bilibili prompt text
	local icon_size = round(self.font_size * 1.1)
	local icon_x = ax + round(pill_h * 0.52)
	local cy = round(ay + pill_h / 2)
	ass:icon(icon_x, cy, icon_size, 'edit', {
		color = fg,
		opacity = visibility * 0.75,
	})

	local text_ax = icon_x + round(icon_size * 0.72)
	local text_bx = btn_ax - round(pill_h * 0.35)
	if text_bx > text_ax + 24 then
		local label = '发个友善的弹幕见证当下'
		local text_opts = {
			size = self.font_size,
			color = fg,
			border = math.max(0.5, options.text_border * 0.5) * state.scale,
			border_color = bg,
			opacity = visibility * (is_hover and 0.96 or 0.80),
			clip = string.format('\\clip(%d,%d,%d,%d)', text_ax, ay, text_bx, by),
		}
		if text_width(label, text_opts) > (text_bx - text_ax) then
			label = '发个友善的弹幕'
		end
		ass:txt(text_ax, cy, 4, label, text_opts)
	end

	if self:can_show_tooltip() then
		local tip = self.danmaku_count > 0
			and string.format('左键：发弹幕（已加载 %d 条）  |  右键：搜索/换源', self.danmaku_count)
			or '左键：发送弹幕  |  右键：搜索/换源'
		ass:tooltip(self, tip)
	end

	return ass
end

return DanmakuPill
