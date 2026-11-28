-- Vela runtime bootstrap: dynamically resolves portable cookies.txt and optional proxy
-- for ytdl-raw-options without hardcoding drive letters or machine-local proxies.
local mp = require 'mp'
local msg = require 'mp.msg'
local opt = require 'mp.options'
local utils = require 'mp.utils'

local opts = {
    cookies = '~~/cookies.txt',
    proxy = '',
}
opt.read_options(opts, 'vela_bootstrap')

local function apply_ytdl_options()
    local raw = mp.get_property_native('options/ytdl-raw-options')
    if type(raw) ~= 'table' then
        raw = {}
    end

    local changed = false

    if opts.cookies and opts.cookies ~= '' and not raw['cookies'] then
        local expanded = mp.command_native({'expand-path', opts.cookies})
        if expanded and expanded ~= '' and utils.file_info(expanded) then
            raw['cookies'] = expanded:gsub('\\', '/')
            changed = true
            msg.info('vela_bootstrap: attached ytdl cookies -> ' .. raw['cookies'])
        end
    end

    if opts.proxy and opts.proxy ~= '' and not raw['proxy'] then
        raw['proxy'] = opts.proxy
        changed = true
        msg.info('vela_bootstrap: attached ytdl proxy -> ' .. raw['proxy'])
    end

    if changed then
        mp.set_property_native('options/ytdl-raw-options', raw)
    end
end

apply_ytdl_options()
