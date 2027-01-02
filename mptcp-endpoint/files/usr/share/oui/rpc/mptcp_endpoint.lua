local M = {}

local cjson = require 'cjson'

local STATUS_FILE = '/var/run/mptcp-endpoint/status.json'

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

local function to_bool(value)
    if value == true or value == 1 or value == '1' or value == 'true' then
        return true
    end
    if value == false or value == 0 or value == '0' or value == 'false' then
        return false
    end
    return nil
end

local function read_status()
    local file = io.open(STATUS_FILE, 'r')
    if not file then
        return { available = false }
    end
    local data = file:read('*a')
    file:close()
    if not data or data == '' then
        return { available = false }
    end
    local ok, obj = pcall(cjson.decode, data)
    if not ok or type(obj) ~= 'table' then
        return { available = false }
    end
    obj.available = true
    return obj
end

local function read_config()
    local enabled = to_bool(uci_get('mptcp-endpoint.settings.enabled', '1'))
    if enabled == nil then
        enabled = true
    end
    return {
        enabled = enabled,
        interval = tonumber(uci_get('mptcp-endpoint.settings.interval', '5')) or 5,
        window = tonumber(uci_get('mptcp-endpoint.settings.window', '30')) or 30,
        probation = tonumber(uci_get('mptcp-endpoint.settings.probation', '180')) or 180,
        promote_hold = tonumber(uci_get('mptcp-endpoint.settings.promote_hold', '60')) or 60,
        demote_hold = tonumber(uci_get('mptcp-endpoint.settings.demote_hold', '30')) or 30,
        bad_demote_hold = tonumber(uci_get('mptcp-endpoint.settings.bad_demote_hold', '10')) or 10,
        min_primary_links = tonumber(uci_get('mptcp-endpoint.settings.min_primary_links', '2')) or 2,
        min_primary_sims = tonumber(uci_get('mptcp-endpoint.settings.min_primary_sims', '2')) or 2,
        allow_promote_c = to_bool(uci_get('mptcp-endpoint.settings.allow_promote_c', '0')) or false,
        relative_eval = to_bool(uci_get('mptcp-endpoint.settings.relative_eval', '1')),
        relative_scope = uci_get('mptcp-endpoint.settings.relative_scope', 'kind'),
        relative_rtt_ratio = tonumber(uci_get('mptcp-endpoint.settings.relative_rtt_ratio', '1.8')) or 1.8,
        relative_rtt_margin = tonumber(uci_get('mptcp-endpoint.settings.relative_rtt_margin', '40')) or 40,
        relative_loss_margin = tonumber(uci_get('mptcp-endpoint.settings.relative_loss_margin', '3')) or 3,
        relative_jitter_ratio = tonumber(uci_get('mptcp-endpoint.settings.relative_jitter_ratio', '2.0')) or 2.0,
        relative_jitter_margin = tonumber(uci_get('mptcp-endpoint.settings.relative_jitter_margin', '25')) or 25,
        relative_penalty_margin = tonumber(uci_get('mptcp-endpoint.settings.relative_penalty_margin', '15')) or 15,
        relative_use_good_floor = to_bool(uci_get('mptcp-endpoint.settings.relative_use_good_floor', '1')),
        relative_release_hysteresis = to_bool(uci_get('mptcp-endpoint.settings.relative_release_hysteresis', '1')),
        relative_guard = to_bool(uci_get('mptcp-endpoint.settings.relative_guard', '1')),
        reference_sticky = tonumber(uci_get('mptcp-endpoint.settings.reference_sticky', '6')) or 6,
        reference_switch_margin = tonumber(uci_get('mptcp-endpoint.settings.reference_switch_margin', '15')) or 15,
        emergency_anchor = to_bool(uci_get('mptcp-endpoint.settings.emergency_anchor', '1')),
        emergency_c_count = tonumber(uci_get('mptcp-endpoint.settings.emergency_c_count', '2')) or 2,
        emergency_allow_d = to_bool(uci_get('mptcp-endpoint.settings.emergency_allow_d', '1')),
        emergency_d_count = tonumber(uci_get('mptcp-endpoint.settings.emergency_d_count', '1')) or 1,
        anchor_sticky = tonumber(uci_get('mptcp-endpoint.settings.anchor_sticky', '10')) or 10,
        probe_grace = tonumber(uci_get('mptcp-endpoint.settings.probe_grace', '20')) or 20,
        load_aware = to_bool(uci_get('mptcp-endpoint.settings.load_aware', '1')),
        load_window = tonumber(uci_get('mptcp-endpoint.settings.load_window', '60')) or 60,
        load_base_window = tonumber(uci_get('mptcp-endpoint.settings.load_base_window', '600')) or 600,
        load_min_samples = tonumber(uci_get('mptcp-endpoint.settings.load_min_samples', '4')) or 4,
        load_min_queue_delay = tonumber(uci_get('mptcp-endpoint.settings.load_min_queue_delay', '30')) or 30,
        load_min_tx_kbps = tonumber(uci_get('mptcp-endpoint.settings.load_min_tx_kbps', '500')) or 500,
        load_tx_peak_ratio = tonumber(uci_get('mptcp-endpoint.settings.load_tx_peak_ratio', '0.4')) or 0.4,
        load_corr_min = tonumber(uci_get('mptcp-endpoint.settings.load_corr_min', '0.5')) or 0.5,
        load_max_queue_delay = tonumber(uci_get('mptcp-endpoint.settings.load_max_queue_delay', '250')) or 250,
    }
end

-- 读取配置
function M.get_config(params)
    local cfg = read_config()
    cfg.mode = trim(exec('uci -q get global.global.mode 2>/dev/null'))
    return cfg
end

-- 查询运行状态
function M.get_status(params)
    local status = read_status()
    status.enabled = to_bool(uci_get('mptcp-endpoint.settings.enabled', '1'))
    if status.enabled == nil then
        status.enabled = true
    end
    status.mode = trim(exec('uci -q get global.global.mode 2>/dev/null'))
    return status
end

-- 设置启用/关闭开关，并启动或停止服务
function M.set_enabled(params)
    local value = params and params.enabled
    local on = to_bool(value)
    if on == nil then
        return { ok = false, error = 'enabled 参数必须为布尔值' }
    end
    local val = on and '1' or '0'
    exec("uci -q set mptcp-endpoint.settings.enabled='" .. val .. "' && uci -q commit mptcp-endpoint")
    if on then
        exec('/etc/init.d/mptcp-endpoint enable >/dev/null 2>&1; /etc/init.d/mptcp-endpoint start >/dev/null 2>&1')
    else
        exec('/etc/init.d/mptcp-endpoint stop >/dev/null 2>&1')
        -- 关闭接管交还给 mptcp init：当前仍是聚合模式时重载 endpoint 配置
        if trim(exec('uci -q get global.global.mode 2>/dev/null')) == 'aggregate' then
            os.execute('sleep 1; /etc/init.d/mptcp reload >/dev/null 2>&1')
        end
    end
    return { ok = true, enabled = on, status = read_status() }
end

return M
