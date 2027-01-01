local M = {}

local cjson = require 'cjson'

local STATUS_FILE = '/var/run/bootmode/status.json'
local DONE_FILE = '/var/run/bootmode/done'

local function exec(command)
    local pp = io.popen(command)
    if not pp then
        return ''
    end
    local data = pp:read('*a') or ''
    pp:close()
    return data
end

local function trim(value)
    return tostring(value or ''):match('^%s*(.-)%s*$')
end

local function uci_get(key, default)
    local out = trim(exec("uci -q get '" .. key .. "' 2>/dev/null"))
    if out == '' then
        return default
    end
    return out
end

local function parse_int(value)
    local n = tonumber(value)
    if not n or n ~= math.floor(n) then
        return nil
    end
    return math.floor(n)
end

local function clamp_int(value, default, min, max)
    local n = parse_int(value)
    if not n or n < min or n > max then
        return default
    end
    return n
end

local function parse_float(value)
    local n = tonumber(value)
    if not n or n ~= n then
        return nil
    end
    return n
end

local function clamp_float(value, default, min, max)
    local n = parse_float(value)
    if not n or n < min or n > max then
        return default
    end
    return n
end

local function to_bool(value)
    if value == true or value == 1 or value == '1' or value == 'true' then
        return true
    end
    if value == false or value == 0 or value == '0' or value == 'false' then
        return false
    end
    return nil
end

local SIM_DEFS = {
    { ifname = 'sim4', index = 4, alias = '5G-4' },
    { ifname = 'sim5', index = 5, alias = '5G-5' },
}

local function read_config()
    local settings_enabled = to_bool(uci_get('bootmode.settings.enabled', '1'))
    if settings_enabled == nil then
        settings_enabled = true
    end
    local probe_seconds = clamp_int(uci_get('bootmode.settings.probe_seconds', '300'), 300, 1, 3600)
    local sims = {}

    for _, def in ipairs(SIM_DEFS) do
        local prefix = 'bootmode.' .. def.ifname
        local enabled = to_bool(uci_get(prefix .. '.enabled', '1'))
        if enabled == nil then
            enabled = true
        end
        sims[#sims + 1] = {
            ifname = def.ifname,
            index = def.index,
            alias = def.alias,
            enabled = enabled,
            rtt = clamp_int(uci_get(prefix .. '.rtt', '100'), 100, 1, 5000),
            jitter = clamp_int(uci_get(prefix .. '.jitter', '60'), 60, 1, 2000),
            mos = clamp_float(uci_get(prefix .. '.mos', '3.5'), 3.5, 1, 5),
            rsrp = clamp_int(uci_get(prefix .. '.rsrp', '-105'), -105, -140, -40),
        }
    end

    return {
        probeSeconds = probe_seconds,
        enabled = settings_enabled,
        initialMode = 'balance',
        fallbackMode = 'aggregate',
        sims = sims,
    }
end

local function read_status()
    local file = io.open(STATUS_FILE, 'r')
    if not file then
        return { available = false, phase = 'unknown' }
    end
    local data = file:read('*a')
    file:close()
    if not data or data == '' then
        return { available = false, phase = 'unknown' }
    end
    local ok, obj = pcall(cjson.decode, data)
    if not ok or type(obj) ~= 'table' then
        return { available = false, phase = 'unknown' }
    end
    obj.available = true
    return obj
end

local function validate_strategy(params)
    if type(params) ~= 'table' then
        return nil, '参数格式错误'
    end

    local probe_seconds = parse_int(params.probeSeconds)
    if not probe_seconds or probe_seconds < 1 or probe_seconds > 3600 then
        return nil, '探测时长需在 1 ~ 3600 秒之间'
    end

    if type(params.sims) ~= 'table' then
        return nil, '缺少 SIM 配置'
    end

    local by_name = {}
    for _, item in ipairs(params.sims) do
        if type(item) == 'table' then
            local name = tostring(item.ifname or item.name or '')
            if name == 'sim4' or name == 'sim5' then
                by_name[name] = item
            end
        end
    end

    local sims = {}
    local enabled_count = 0
    for _, def in ipairs(SIM_DEFS) do
        local item = by_name[def.ifname]
        if not item then
            return nil, '缺少 SIM ' .. tostring(def.index) .. ' 配置'
        end

        local enabled = to_bool(item.enabled)
        if enabled == nil then
            return nil, 'SIM ' .. tostring(def.index) .. ' 启用状态不正确'
        end

        local rtt = parse_int(item.rtt)
        if not rtt or rtt < 1 or rtt > 5000 then
            return nil, 'SIM ' .. tostring(def.index) .. ' 的 RTT 阈值需在 1 ~ 5000 之间'
        end

        local jitter = parse_int(item.jitter)
        if not jitter or jitter < 1 or jitter > 2000 then
            return nil, 'SIM ' .. tostring(def.index) .. ' 的抖动阈值需在 1 ~ 2000 之间'
        end

        local mos = parse_float(item.mos)
        if not mos or mos < 1 or mos > 5 then
            return nil, 'SIM ' .. tostring(def.index) .. ' 的 MOS 阈值需在 1 ~ 5 之间'
        end

        local rsrp = parse_int(item.rsrp)
        if not rsrp or rsrp < -140 or rsrp > -40 then
            return nil, 'SIM ' .. tostring(def.index) .. ' 的 RSRP 阈值需在 -140 ~ -40 之间'
        end

        if enabled then
            enabled_count = enabled_count + 1
        end

        sims[#sims + 1] = {
            ifname = def.ifname,
            index = def.index,
            alias = def.alias,
            enabled = enabled,
            rtt = rtt,
            jitter = jitter,
            mos = mos,
            rsrp = rsrp,
        }
    end

    if enabled_count == 0 then
        return nil, '请至少启用一张 SIM 卡参与启动探测'
    end

    return {
        probeSeconds = probe_seconds,
        sims = sims,
    }
end

local function write_config(strategy)
    local cmds = {}
    local function add(cmd)
        cmds[#cmds + 1] = cmd
    end

    add("uci -q set bootmode.settings.enabled='1'")
    add(string.format("uci -q set bootmode.settings.probe_seconds='%d'", strategy.probeSeconds))
    add("uci -q set bootmode.settings.initial_mode='balance'")
    add("uci -q set bootmode.settings.fallback_mode='aggregate'")

    for _, sim in ipairs(strategy.sims) do
        local prefix = 'bootmode.' .. sim.ifname
        if trim(exec("uci -q get '" .. prefix .. "' 2>/dev/null")) == '' then
            add("uci -q set " .. prefix .. "='sim'")
        end
        add(string.format("uci -q set %s.enabled='%s'", prefix, sim.enabled and '1' or '0'))
        add(string.format("uci -q set %s.rtt='%d'", prefix, sim.rtt))
        add(string.format("uci -q set %s.jitter='%d'", prefix, sim.jitter))
        add(string.format("uci -q set %s.mos='%g'", prefix, sim.mos))
        add(string.format("uci -q set %s.rsrp='%d'", prefix, sim.rsrp))
    end
    add('uci -q commit bootmode')

    local script = table.concat(cmds, ' && ') .. ' >/dev/null 2>&1'
    exec(script)
end

local function restart_boot_probe()
    exec('/etc/init.d/bootmode stop >/dev/null 2>&1')
    exec('rm -f /var/run/bootmode/done /var/run/bootmode/stop')
    exec('/etc/init.d/bootmode start >/dev/null 2>&1')
end

local function trigger_reload_if_running()
    local done = io.open(DONE_FILE, 'r')
    if done then
        done:close()
        return
    end
    local status = read_status()
    local phase = status and status.phase or ''
    if phase == 'waiting' or phase == 'probing' then
        restart_boot_probe()
    end
end

-- 读取隐藏页面配置
function M.get_config(params)
    return read_config()
end

-- 保存隐藏页面配置
function M.save_config(params)
    local strategy, err = validate_strategy(params)
    if not strategy then
        return { ok = false, error = err }
    end

    write_config(strategy)
    trigger_reload_if_running()

    local config = read_config()
    config.ok = true
    return config
end

-- 查询开机探测状态与结果
function M.get_status(params)
    return read_status()
end

-- 停止当前探测（保持当前工作模式，不触发模式切换）
function M.stop_probe(params)
    exec('/usr/sbin/bootmode stop_probe >/dev/null 2>&1')
    return { ok = true, status = read_status() }
end

-- 使用已保存配置重新开始一轮探测
function M.restart_probe(params)
    restart_boot_probe()
    return { ok = true, status = read_status() }
end

return M
