-- Silently ensures local danmu_api multi-source aggregator is running.
local mp = require 'mp'
local msg = require 'mp.msg'
local opt = require 'mp.options'
local utils = require 'mp.utils'

local opts = {
    enabled = true,
    endpoint = 'http://127.0.0.1:9321/87654321/api/v2/favorite/list',
    launcher = '~~/../danmu_api/start_hidden.vbs',
}
opt.read_options(opts, 'vela_danmu')

if not opts.enabled then return end

local vbs_path = mp.command_native({'expand-path', opts.launcher})
if not vbs_path or vbs_path == '' or not utils.file_info(vbs_path) then return end

mp.command_native_async({
    name = 'subprocess',
    args = { 'curl', '-s', '--max-time', '2', '-o', 'NUL', opts.endpoint },
    capture_stdout = false,
    capture_stderr = false,
    playback_only = false,
}, function(success, res)
    if not success or not res or res.status ~= 0 then
        msg.info('Starting local danmu_api server in background...')
        mp.command_native_async({
            name = 'subprocess',
            args = { 'wscript.exe', '//B', vbs_path },
            detach = true,
            playback_only = false,
        }, function() end)
    end
end)
