#!/bin/bash

ifname=$1               # 逻辑网口名, 如sim1 wan1

SIM_ICCID=""            # SIM卡的ICCID
SIM_IMSI=""             # SIM卡的IMSI
SIM_STATUS=""           # SIM卡状态的字符串描述
SIM_C5GREG=""           # 5G Core 注册状态,即终端在 5G 核心网 的注册状态
SIM_CREG=""             # EPS域注册状态,即LTE注册状态
SIM_PLMN=""             # 运营商信息
SIM_FREQ=""             # LTE/NR工作频率查询,当前小区的频率信息
SIM_MONSC=""            # 当前驻留小区信息
SIM_MONNC=""            # 相邻小区信息
SIM_IPv4=""             # 拨号成功后获取到的IPv4地址
SIM_IPv6=""             # 拨号成功后获取到的IPv6地址

DIAL_CID=1              # 拨号使用的PDP上下文索引
DIAL_APN=""             # 拨号使用的APN
DIAL_NET=""             # 入网方式配置: AUTO SA NSA LTE

DIAL_AUTH_TYPE=""       # 鉴权方式: NONE PAP CHAP
DIAL_AUTH_USER=""       # 用户名
DIAL_AUTH_PASSWD=""     # 密码

NR_LOCK_ENABLE=""       # NR锁频/锁小区使能: 0-关闭锁频功能; 1-启用锁定频点功能; 2-启用锁定小区功能; 3-启用锁定Band功能
NR_LOCK_PCID=""         # NR PCID
NR_LOCK_BAND=""         # NR频段
NR_LOCK_FREQ=""         # NR频点
NR_LOCK_SCS=""          # NR子载波间隔
NR_FREQLOCK_JSON="{}"   # JSON格式的NR锁频/锁小区信息

LTE_LOCK_ENABLE=""      # LTE锁频/锁小区使能: 0-关闭锁频功能; 1-启用锁定频点功能; 2-启用锁定小区功能; 3-启用锁定Band功能
LTE_LOCK_PCID=""        # LTE PCID
LTE_LOCK_BAND=""        # LTE频段
LTE_LOCK_FREQ=""        # LTE频点
LTE_FREQLOCK_JSON="{}"  # JSON格式的LTE锁频/锁小区信息

. /usr/share/omr/lib/sim_log.sh

function _log()
{
    sim_log "$*"
}

# 保存到tmpfs
function _save()
{
    local item=$1       # 参数项
    local state=$2      # 参数值

    local statusfs="/tmp/tracker-sim/${ifname}"
    [ -d ${statusfs} ] || mkdir -p ${statusfs}

    # JSON 美化
    case "${state}" in
        {*}|\[{*)
            echo "${state}" | jq . > "${statusfs}/${item}"
            ;;
        *)
            echo "${state}" > "${statusfs}/${item}"
            ;;
    esac
}

# 由 tracker-sim 在 source 本文件前通过 check_base 设置的 sysfs 变量
# 在此处统一保存到 tmpfs
_save "ifname" "${ifname}"
_save "sysfs" "${sysfs}"
_save "ttyUSB" "${ttyUSB}"
_save "interface" "${interface}"
_save "VID" "${VID}"
_save "PID" "${PID}"

# ==================== AT 指令目录(JSON) ====================
# 所有 AT 指令模板与功能描述集中存放在 JSON 中, 脚本只通过语义 key 调用
AT_JSON="/usr/share/omr/lib/modules/34663301/34663301.json"
# 这些变量在 tracker-sim 常驻进程中跨 source 保留, 用于跳过重复加载
AT_CATALOG_SIG="${AT_CATALOG_SIG:-}"
AT_CATALOG_OK="${AT_CATALOG_OK:-0}"
_AT_RENDERED="${_AT_RENDERED:-}"

# 将 JSON 指令目录加载到内存变量 AT_CMD_<key>/AT_DESC_<key>/AT_EXPECT_<key>
# 使用 sig 守卫, 同一进程(含每轮被重新 source)只解析一次, 不按指令重复读文件
function _at_catalog_load()
{
    if [ "${AT_CATALOG_SIG}" = "${AT_JSON}" ]; then
        [ "${AT_CATALOG_OK}" = "1" ]
        return $?
    fi
    AT_CATALOG_SIG="${AT_JSON}"
    AT_CATALOG_OK=0

    [ -f "${AT_JSON}" ] || { _log "AT catalog not found: ${AT_JSON}"; return 1; }

    local loader=""
    loader=$(jq -r '
        .commands | to_entries[] | (
            ("AT_CMD_" + .key + "=" + (.value.cmd | @sh)),
            ("AT_DESC_" + .key + "=" + ((.value.desc // "") | @sh)),
            ("AT_EXPECT_" + .key + "=" + ((.value.expect // "ok") | @sh))
        )
    ' "${AT_JSON}" 2>/dev/null) || { _log "failed to load AT catalog: ${AT_JSON}"; return 1; }
    [ -n "${loader}" ] || { _log "empty AT catalog: ${AT_JSON}"; return 1; }

    eval "${loader}"
    AT_CATALOG_OK=1
    return 0
}

# 渲染指令/描述模板: 将 {name} 替换为传入值
# 只做字面量拼接, 不经过 eval, 值中的引号/$/& 等字符不会被解释
function _at_render()
{
    local tpl=$1
    shift

    local kv="" k="" v="" pat="" prefix="" rest=""
    for kv in "$@"; do
        k="${kv%%=*}"
        v="${kv#*=}"
        pat="{${k}}"
        while :; do
            case "${tpl}" in
                *${pat}*) ;;
                *) break ;;
            esac
            prefix="${tpl%%${pat}*}"
            rest="${tpl#*${pat}}"
            tpl="${prefix}${v}${rest}"
        done
    done

    _AT_RENDERED="${tpl}"
}

# 执行语义化 AT 指令: at_send <key> <ttyUSB> [参数名=值 ...]
# 指令模板/功能描述来自 JSON, 应答存入 _AT_RES; expect=none 的指令不要求返回 OK
function at_send()
{
    local key=$1
    local ttyUSB=$2
    shift 2

    case "${key}" in
        ''|*[!a-z0-9_]*) _log "invalid AT command key: ${key}"; return 1 ;;
    esac

    _at_catalog_load || return 1

    local cmd_tpl="" desc_tpl="" expect="" cmd="" desc=""
    eval "cmd_tpl=\${AT_CMD_${key}}"
    eval "desc_tpl=\${AT_DESC_${key}}"
    eval "expect=\${AT_EXPECT_${key}}"

    [ -n "${cmd_tpl}" ] || { _log "unknown AT command key: ${key}"; return 1; }

    if [ -n "${desc_tpl}" ]; then
        _at_render "${desc_tpl}" "$@"
        desc="${_AT_RENDERED}"
        # 描述缺参数不影响指令执行, 仅跳过功能日志
        case "${desc}" in
            *"{"*"}"*) desc="" ;;
        esac
        [ -n "${desc}" ] && _log "[功能] ${desc}"
    fi

    _at_render "${cmd_tpl}" "$@"
    cmd="${_AT_RENDERED}"
    case "${cmd}" in
        *"{"*"}"*) _log "AT command ${key} has unresolved placeholder: ${cmd}"; return 1 ;;
    esac

    if [ "${expect}" = "none" ]; then
        # 不要求返回OK的指令(如AT^RESET), 失败也不作为调用失败
        _exec_at "${cmd}" "${ttyUSB}"
        return 0
    fi

    _exec_at "${cmd}" "${ttyUSB}" || return 1
    return 0
}

# CME错误码转成字符串 (3GPP TS 27.007)
errMsg=""
function CNE_ERROR_MSG
{
    # 从AT指令返回值中提取CME ERROR码,如 "+CME ERROR: 4"
    local code=$(echo "$1" | sed -n 's/.*+CME ERROR: *\([0-9]\+\).*/\1/p')
    [ -z "$code" ] && return

    case "$code" in
        0)  errMsg="phone failure" ;;
        1)  errMsg="no connection to phone" ;;
        2)  errMsg="phone-adaptor link reserved" ;;
        3)  errMsg="operation not allowed" ;;
        4)  errMsg="operation not supported" ;;
        5)  errMsg="PH-SIM PIN required" ;;
        6)  errMsg="PH-FSIM PIN required" ;;
        7)  errMsg="PH-FSIM PUK required" ;;
        10) errMsg="SIM not inserted" ;;
        11) errMsg="SIM PIN required" ;;
        12) errMsg="SIM PUK required" ;;
        13) errMsg="SIM failure" ;;
        14) errMsg="SIM busy" ;;
        15) errMsg="SIM wrong" ;;
        16) errMsg="incorrect password" ;;
        17) errMsg="SIM PIN2 required" ;;
        18) errMsg="SIM PUK2 required" ;;
        20) errMsg="memory full" ;;
        21) errMsg="invalid index" ;;
        22) errMsg="not found" ;;
        23) errMsg="memory failure" ;;
        24) errMsg="text string too long" ;;
        25) errMsg="invalid characters in text string" ;;
        26) errMsg="dial string too long" ;;
        27) errMsg="invalid characters in dial string" ;;
        30) errMsg="no network service" ;;
        31) errMsg="network timeout" ;;
        32) errMsg="network not allowed - emergency calls only" ;;
        40) errMsg="network personalization PIN required" ;;
        41) errMsg="network personalization PUK required" ;;
        42) errMsg="network subset personalization PIN required" ;;
        43) errMsg="network subset personalization PUK required" ;;
        44) errMsg="service provider personalization PIN required" ;;
        45) errMsg="service provider personalization PUK required" ;;
        46) errMsg="corporate personalization PIN required" ;;
        47) errMsg="corporate personalization PUK required" ;;
        48) errMsg="hidden key required" ;;
        49) errMsg="EAP method not supported" ;;
        50) errMsg="incorrect parameters" ;;
        55) errMsg="operation not allowed because of MT functionality restrictions" ;;
        100) errMsg="unknown" ;;
        103) errMsg="Illegal MS" ;;
        106) errMsg="Illegal ME" ;;
        107) errMsg="GPRS services not allowed" ;;
        111) errMsg="PLMN not allowed" ;;
        112) errMsg="Location area not allowed" ;;
        113) errMsg="roaming not allowed in this location area" ;;
        132) errMsg="service option not supported" ;;
        133) errMsg="requested service option not subscribed" ;;
        134) errMsg="service option temporarily out of order" ;;
        148) errMsg="unspecified GPRS error" ;;
        149) errMsg="PDP authentication failure" ;;
        150) errMsg="invalid mobile class" ;;
        151) errMsg="VBS/VGCS not supported by the network" ;;
        152) errMsg="no service subscription on SIM" ;;
        153) errMsg="no subscription for group ID" ;;
        154) errMsg="group ID not activated on SIM" ;;
        155) errMsg="no matching notification" ;;
        156) errMsg="VBS/VGCS call already present" ;;
        157) errMsg="congestion" ;;
        158) errMsg="network failure" ;;
        159) errMsg="uplink busy" ;;
        160) errMsg="no access rights for SIM file" ;;
        161) errMsg="no subscription for priority" ;;
        162) errMsg="operation not applicable or not possible" ;;
        163) errMsg="file not exist" ;;
        171) errMsg="service not provisioned" ;;
        181) errMsg="unsupported QCI value" ;;
        300) errMsg="PDP ACT LIMIT" ;;
        301) errMsg="network selection menu disable" ;;
        302) errMsg="CS service exist" ;;
        303) errMsg="FDN failed" ;;
        304) errMsg="call control failed" ;;
        305) errMsg="call control beyond capability" ;;
        306) errMsg="IMS not support" ;;
        307) errMsg="IMS service exist" ;;
        308) errMsg="IMS voice domain PS only" ;;
        309) errMsg="IMS stack time out" ;;
        310) errMsg="no RF" ;;
        311) errMsg="IMS open, LTE not support" ;;
        700) errMsg="APN length illegal" ;;
        701) errMsg="APN syntactical error" ;;
        702) errMsg="set APN before set auth" ;;
        703) errMsg="auth type illegal" ;;
        704) errMsg="user name too long" ;;
        705) errMsg="user password too long" ;;
        706) errMsg="access number too long" ;;
        707) errMsg="call cid in operation" ;;
        708) errMsg="bearer type not default" ;;
        709) errMsg="call cid invalid" ;;
        710) errMsg="call cid active" ;;
        711) errMsg="bearer type illegal" ;;
        712) errMsg="must exist default type cid" ;;
        713) errMsg="PDN type illegal" ;;
        714) errMsg="IPV4 address alloc type illegal" ;;
        715) errMsg="link cid invalid" ;;
        716) errMsg="no such element" ;;
        717) errMsg="missing resource" ;;
        750) errMsg="USB change to VCOM at diag connect" ;;
        751) errMsg="decrypt PIN fail" ;;
        752) errMsg="verify PIN fail" ;;
        753) errMsg="encrypt PIN fail" ;;
        754) errMsg="not find file" ;;
        755) errMsg="not find NV" ;;
        756) errMsg="modem id error" ;;
        757) errMsg="write NV timeout" ;;
        758) errMsg="NV not support" ;;
        759) errMsg="function disable" ;;
        760) errMsg="SCI error" ;;
        761) errMsg="EMAT open channel error" ;;
        762) errMsg="EMAT open channel cnf error" ;;
        763) errMsg="EMAT close channel error" ;;
        764) errMsg="EMAT close channel cnf error" ;;
        765) errMsg="EMAT get eid error" ;;
        766) errMsg="EMAT get eid data error" ;;
        767) errMsg="EMAT get pkid error" ;;
        768) errMsg="EMAT get pkid data error" ;;
        769) errMsg="EMAT clean profile error" ;;
        770) errMsg="EMAT clean profile data error" ;;
        771) errMsg="EMAT check profile error" ;;
        772) errMsg="EMAT check profile data error" ;;
        773) errMsg="EMAT TPDU cnf error" ;;
        774) errMsg="EMAT TPDU data store error" ;;
        775) errMsg="PIH switch drv error" ;;
        776) errMsg="PIH switch is not enable" ;;
        777) errMsg="PIH switch query error" ;;
        778) errMsg="CARRIER malloc fail" ;;
        779) errMsg="CARRIER read NV original data error" ;;
        780) errMsg="CARRIER file len error" ;;
        781) errMsg="CARRIER NV len error" ;;
        782) errMsg="CARRIER write NV free fail" ;;
        783) errMsg="CARRIER NV error" ;;
        784) errMsg="not found sync source temporarily" ;;
        785) errMsg="CARRIER HMAC verify fail" ;;
        786) errMsg="not in NR normal service" ;;
        787) errMsg="no need repeat again" ;;
        788) errMsg="only set MSD data not start ECALL" ;;
        789) errMsg="NR error" ;;
        65284) errMsg="SPN file content error" ;;
        65285) errMsg="read SPN file rejected" ;;
        65286) errMsg="SPN file not exist" ;;
        *)   errMsg="unknown CME error: $code" ;;
    esac

    _log "CME ERROR ${code}: ${errMsg}"
    # logger -t "NCM" "ifname:${ifname} CME ERROR ${code}: ${errMsg}"
}

# 将所有执行的AT指令保存到 /tmp/tracker-sim/<ifname>/at_log.jsonl
# 每条 AT 指令及其完整响应保存为一条 JSONL 记录,并带有单调递增 seq
# 采用双文件轮转,避免因 truncate 导致前端增量读取时丢失日志
function _next_at_log_seq()
{
    local log_dir="/tmp/tracker-sim/${ifname}"
    local seq_file="${log_dir}/at_log.seq"
    local seq=0

    [ -f "$seq_file" ] && seq=$(cat "$seq_file" 2>/dev/null)
    case "$seq" in
        ''|*[!0-9]*) seq=0 ;;
    esac

    seq=$((seq + 1))
    echo "$seq" > "$seq_file"
    echo "$seq"
}

function _rotate_at_log_if_needed()
{
    local log_dir="/tmp/tracker-sim/${ifname}"
    local log_file="${log_dir}/at_log.jsonl"
    local log_file_prev="${log_dir}/at_log.jsonl.1"
    local MAX_LOG_ENTRIES=300

    [ -f "$log_file" ] || return 0

    local entry_count=$(wc -l < "$log_file" 2>/dev/null)
    case "$entry_count" in
        ''|*[!0-9]*) entry_count=0 ;;
    esac

    if [ "$entry_count" -ge "$MAX_LOG_ENTRIES" ]; then
        rm -f "$log_file_prev"
        mv "$log_file" "$log_file_prev"
    fi
}

function at_log()
{
    local ttyUSB=$1
    local atcmd=$2
    local at_res=$3

    local log_dir="/tmp/tracker-sim/${ifname}"
    local log_file="${log_dir}/at_log.jsonl"
    local seq=""
    local ts=""
    local entry_json=""

    mkdir -p "$log_dir"
    _rotate_at_log_if_needed

    seq=$(_next_at_log_seq)
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    entry_json=$(jq -cn \
        --arg seq "$seq" \
        --arg ts "$ts" \
        --arg tty "$ttyUSB" \
        --arg cmd "$atcmd" \
        --arg res "$at_res" \
        '{seq: ($seq | tonumber), ts: $ts, tty: $tty, cmd: $cmd, res: $res}')

    [ -n "$entry_json" ] && echo "$entry_json" >> "$log_file"
}

# 执行AT指令,结果存入_AT_RES全局变量,成功返回0,失败返回1
function _exec_at
{
    local ATCMD=$1
    local ttyUSB=$2

    _log "${ATCMD}"
    # logger -t "NCM" "ifname:${ifname} ${ATCMD} ${ttyUSB}"

    # 与 OUI 短信查询共用串口锁，避免并发 AT 指令交错破坏响应
    _AT_RES=$(flock -x "/tmp/oui-at-$(basename "$ttyUSB").lock" sms_tool -D -d "$ttyUSB" at "$ATCMD" 2>/dev/null | tr -d '\r')

    at_log "${ttyUSB}" "${ATCMD}" "${_AT_RES}"

    # 记录返回内容(所有AT指令统一在此输出, 含各查询指令)
    _log "${ATCMD} res: $(echo "${_AT_RES}" | tr '\n' ' ')"

    if [ -z "$_AT_RES" ] || ! echo "$_AT_RES" | grep -q "OK"; then
        _log "failed to execute $1 by ${ttyUSB}! res=${_AT_RES}"
        # logger -t "NCM" "ifname:${ifname} failed to execute $1 by ${ttyUSB}! res=${_AT_RES}"
        CNE_ERROR_MSG "$_AT_RES"
        return 1
    fi

    return 0
}

# 打开回显
function atcmd_init_echo
{
    _log "ifname:${ifname} atcmd_init_echo $1"

    at_send echo_on $1 || return 1

    return 0
}

# 初始化网卡数量为1
function atcmd_init_netnum
{
    at_send netnum_get $1 || return 1

    local NETNUM=$(echo "$_AT_RES" | awk '/^[0-9]+$/{print $1}')
    [ "x${NETNUM}" == "x1" ] && return 0

    at_send netnum_set $1 num=1 || return 1

    return 0
}

# 设置USB端口形态: 固定使用Linux NCM模式(4)
function atcmd_init_usbmode
{
    local target=4   # Linux NCM模式

    at_send usbmode_get $1 || return 1

    local MODE=$(echo "$_AT_RES" | awk '/^[0-9]+$/{print $1}')
    [ "x${MODE}" == "x${target}" ] && return 0

    at_send usbmode_set $1 mode="${target}" || return 1

    return 0
}

# 开启SIM卡热插拔
function atcmd_init_hotplug
{
    at_send hotplug_get $1 || return 1

    local HOTPLUG=$(echo "$_AT_RES" | awk '/\^TDSIMHP:/{print $2}')
    [ "x${HOTPLUG}" == "x1" ] && return 0

    at_send hotplug_set $1 value=1 || return 1

    return 0
}

# 当前时间戳
function atcmd_timestamp()
{
    TIMESTAMP=$(date "+%Y-%m-%d %H:%M:%S")
    _save "timestamp" "${TIMESTAMP}"
}

# 获取运营商信息
function atcmd_get_plmn()
{
    # 查询运营商
    # AT^EONS=1
    # ^EONS: 1,46011,"4E2D56FD75354FE1","4E2D56FD75354FE1",1,"4E2D56FD75354FE1"
    # OK
    at_send plmn_get $1 || return 1

    local eons_fields=""
    local mode=""
    local plmn=""
    local country=""
    local long_name_hex=""
    local short_name_hex=""
    local spn_flag=""
    local spn_name_hex=""
    local long_name=""
    local short_name=""
    local spn_name=""

    eons_fields=$(echo "$_AT_RES" | awk -F'[,:]+' '/\^EONS:/{
        mode=$2
        plmn=$3
        long_name=$4
        short_name=$5
        spn_flag=$6
        spn_name=$7

        gsub(/^[[:space:]]+|[[:space:]]+$/, "", mode)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", plmn)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", long_name)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", short_name)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", spn_flag)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", spn_name)
        gsub(/"/, "", long_name)
        gsub(/"/, "", short_name)
        gsub(/"/, "", spn_name)

        printf "%s\t%s\t%s\t%s\t%s\t%s", mode, plmn, long_name, short_name, spn_flag, spn_name
        exit
    }')

    [ -z "$eons_fields" ] && _log "failed to parse PLMN from AT^EONS=1" && return 1

    IFS='	' read -r mode plmn long_name_hex short_name_hex spn_flag spn_name_hex <<EOF
$eons_fields
EOF

    [ -z "$plmn" ] && _log "PLMN is empty" && return 1

    long_name="$long_name_hex"
    short_name="$short_name_hex"
    spn_name="$spn_name_hex"

    # UCS2 hex -> UTF-8 纯 shell 解码 (无 iconv/xxd 依赖)
    # 逐字节算出八进制值追加到 out, 最后用 %b 一次性输出;
    # 避免 "\\$(printf '%03o' $(( .. | ( .. ) )))" 这种多层嵌套导致编辑器语法高亮错乱
    _ucs2be_hex_to_utf8() {
        local hex="$1"
        local i=0 codepoint dec oct out=""

        while [ $i -lt ${#hex} ]; do
            # 读取 2 字节 (4 个 hex 字符) = 1 个 UCS-2 码点
            codepoint=$(( 0x${hex:i:4} ))
            i=$(( i + 4 ))

            # 跳过起始的 BOM(U+FEFF), 避免名称前缀多出不可见字符
            [ "$codepoint" -eq 65279 ] && continue

            if [ "$codepoint" -lt 128 ]; then
                # U+0000 - U+007F: 1 byte UTF-8
                dec=$codepoint
                oct=$(printf '%03o' "$dec")
                out="$out\\$oct"
            elif [ "$codepoint" -lt 2048 ]; then
                # U+0080 - U+07FF: 2 byte UTF-8
                dec=$(( 0xC0 | (codepoint >> 6) ))
                oct=$(printf '%03o' "$dec")
                out="$out\\$oct"
                dec=$(( 0x80 | (codepoint & 0x3F) ))
                oct=$(printf '%03o' "$dec")
                out="$out\\$oct"
            else
                # U+0800 - U+FFFF: 3 byte UTF-8
                dec=$(( 0xE0 | (codepoint >> 12) ))
                oct=$(printf '%03o' "$dec")
                out="$out\\$oct"
                dec=$(( 0x80 | ((codepoint >> 6) & 0x3F) ))
                oct=$(printf '%03o' "$dec")
                out="$out\\$oct"
                dec=$(( 0x80 | (codepoint & 0x3F) ))
                oct=$(printf '%03o' "$dec")
                out="$out\\$oct"
            fi
        done

        printf '%b' "$out"
    }

    echo "$long_name_hex" | grep -qE '^[0-9A-Fa-f]+$' && [ $(( ${#long_name_hex} % 4 )) -eq 0 ] && \
        long_name=$(_ucs2be_hex_to_utf8 "$long_name_hex")
    echo "$short_name_hex" | grep -qE '^[0-9A-Fa-f]+$' && [ $(( ${#short_name_hex} % 4 )) -eq 0 ] && \
        short_name=$(_ucs2be_hex_to_utf8 "$short_name_hex")
    echo "$spn_name_hex" | grep -qE '^[0-9A-Fa-f]+$' && [ $(( ${#spn_name_hex} % 4 )) -eq 0 ] && \
        spn_name=$(_ucs2be_hex_to_utf8 "$spn_name_hex")

    # 根据 PLMN 从 mccmnc.dat 查找国家名称
    local mccmnc_file="/usr/share/modemdata/libs/mccmnc.dat"
    if [ -f "$mccmnc_file" ]; then
        country=$(grep "^${plmn};" "$mccmnc_file" 2>/dev/null | head -1 | cut -d';' -f2)
    fi

    SIM_PLMN=$(printf '{"mode":"%s","plmn":"%s","country":"%s","long_name":"%s","long_name_hex":"%s","short_name":"%s","short_name_hex":"%s","spn_flag":"%s","spn_name":"%s","spn_name_hex":"%s"}' \
        "$mode" "$plmn" "$country" "$long_name" "$long_name_hex" "$short_name" "$short_name_hex" "$spn_flag" "$spn_name" "$spn_name_hex")

    # {
    #     "mode": "1",
    #     "plmn": "46001",
    #     "country": "China"
    #     "long_name": "中国联通",
    #     "long_name_hex": "4E2D56FD8054901A",
    #     "short_name": "中国联通",
    #     "short_name_hex": "4E2D56FD8054901A",
    #     "spn_flag": "",
    #     "spn_name": "",
    #     "spn_name_hex": ""
    # }


    _save "plmn" "${SIM_PLMN}"

    return 0
}

# 获取apn
function atcmd_get_apn
{
    at_send cgdcont_get $1 || return 1

    local PDP_JSON=$(echo "$_AT_RES" | awk -F',' '/\+CGDCONT:/{
        cid=$1
        sub(/.*CGDCONT: /, "", cid)
        
        pdp_type=$2
        gsub(/"/, "", pdp_type)
        
        apn=$3
        gsub(/"/, "", apn)
        
        pdp_addr=$4
        gsub(/"/, "", pdp_addr)
        
        if(cid==1) printf "{\"cid\":\"%s\",\"pdp_type\":\"%s\",\"apn\":\"%s\",\"pdp_addr\":\"%s\"}", cid,pdp_type,apn,pdp_addr
    }')

    DIAL_APN=$(jsonfilter -s "$PDP_JSON" -e '@.apn' 2>/dev/null)
    [ -z "$DIAL_APN" ] && return 1

    DIAL_APN=apn 
    return 0
}

# 设置apn
function atcmd_set_apn
{
    at_send cgdcont_set $1 apn="$2" || return 1

    return 0
}

# 查询入网方式配置, 注意: 是配置, 不是实时状态
function atcmd_get_net
{
    # 首先查询是否为LTE入网
    at_send syscfgex_get $1 || return 1

    local acqorder=$(echo "$_AT_RES" | awk -F'[,: ]+' '/SYSCFGEX/{printf "acqorder=%s",$2}')
    [ x"${acqorder}" = "x03" ] && DIAL_NET="LTE" && return 0

    # 查询5G入网方式
    at_send c5goption_get $1 || return 1

    eval $(echo "$_AT_RES" | awk -F'[,: ]+' '/C5GOPTION/{printf "nr_sa_support_flag=%s nr_dc_mode=%s gc_access_mode=%s",$2,$3,$4}')

    if [ x"${nr_sa_support_flag}" = "x1" ] && [ x"${nr_dc_mode}" = "x1" ] && [ x"${gc_access_mode}" = "x1" ]; then
        DIAL_NET="AUTO"
    elif [ x"${nr_sa_support_flag}" = "x1" ] && [ x"${nr_dc_mode}" = "x0" ] && [ x"${gc_access_mode}" = "x1" ]; then
        DIAL_NET="SA"
    elif [ x"${nr_sa_support_flag}" = "x0" ] && [ x"${nr_dc_mode}" = "x1" ] && [ x"${gc_access_mode}" = "x0" ]; then
        DIAL_NET="NSA"
    else
        DIAL_NET=""
    fi
}

# 设置入网方式
function atcmd_set_net
{
    NET_SETTING=$(echo "$2" | tr 'a-z' 'A-Z')

    # 避免重复设置
    atcmd_get_net $1 && [ "${DIAL_NET}" == "${NET_SETTING}" ] && return 0

    case "${NET_SETTING}" in
        LTE)
            at_send syscfgex_lte $1 || return 1
            ;;
        SA)
            at_send syscfgex_sa $1 || return 1
            at_send c5goption_only_sa $1 || return 1
            ;;
        NSA)
            at_send syscfgex_5g4g $1 || return 1
            at_send c5goption_only_nsa $1 || return 1
            ;;
        AUTO)
            at_send syscfgex_5g4g $1 || return 1
            at_send c5goption_auto $1 || return 1
            ;;
        *)
            _log "unknown net setting: ${NET_SETTING}"
            return 1
            ;;
    esac

    return 0
}

# 获取鉴权
function atcmd_get_auth
{
    at_send authdata_get $1 || return 1

    local AUTH_JSON=$(echo "$_AT_RES" | awk -F'[,"]+' '/\^AUTHDATA:/{cid=substr($1,index($1," ")+1); if(cid==1) printf "{\"cid\":\"%s\",\"auth_type\":\"%s\",\"passwd\":\"%s\",\"username\":\"%s\",\"plmn\":\"%s\"}", cid,$2,$3,$4,$5}')

    DIAL_AUTH_TYPE=""
    DIAL_AUTH_PASSWD=""
    DIAL_AUTH_USER=""

    local auth_type=$(jsonfilter -s "$AUTH_JSON" -e '@.auth_type' 2>/dev/null)
    local passwd=$(jsonfilter -s "$AUTH_JSON" -e '@.passwd' 2>/dev/null)
    local username=$(jsonfilter -s "$AUTH_JSON" -e '@.username' 2>/dev/null)

    # 鉴权类型: 
    ## 0 - 不使用握手协议
    ## 1 - PAP
    ## 2 - CHAP
    [ -n "${auth_type}" ] && {
        [ "0" = "$auth_type" ] && DIAL_AUTH_TYPE="NONE"
        [ "1" = "$auth_type" ] && DIAL_AUTH_TYPE="PAP"
        [ "2" = "$auth_type" ] && DIAL_AUTH_TYPE="CHAP"
    }

    [ -n "${passwd}" ] && DIAL_AUTH_PASSWD="${passwd}"
    [ -n "${username}" ] && DIAL_AUTH_USER="${username}"

    return 0
}

# 设置鉴权
function atcmd_set_auth
{
    local AUTH_TYPE=$(echo "$2" | tr 'a-z' 'A-Z')
    local AUTH_USER=""
    local AUTH_PASSWD=""
    [ -n "$2" ] && AUTH_USER=$(echo "$3" | tr 'a-z' 'A-Z')
    [ -n "$3" ] && AUTH_PASSWD=$(echo "$4" | tr 'a-z' 'A-Z')

    [ -z "${AUTH_TYPE}" ] && { _log "auth type required!"; return 1; }

    # 不需鉴权
    [ "NONE" == "${AUTH_TYPE}" ] && {
        at_send authdata_none $1 || return 1
        return 0
    }

    # 需要鉴权
    [ -z "${AUTH_USER}" ] && { _log "auth user required!"; return 1; }
    [ -z "${AUTH_PASSWD}" ] && { _log "auth password required!"; return 1; }

    # PAP鉴权
    [ "PAP" == "${AUTH_TYPE}" ] && {
        at_send authdata_pap $1 user="${AUTH_USER}" passwd="${AUTH_PASSWD}" || return 1
        return 0
    }

    # CHAP鉴权
    [ "CHAP" == "${AUTH_TYPE}" ] && {
        at_send authdata_chap $1 user="${AUTH_USER}" passwd="${AUTH_PASSWD}" || return 1
        return 0
    }

    _log "unknown auth type: ${AUTH_TYPE}"
    return 1
}

# 获取模组序列号
function atcmd_get_modem_sn()
{
    at_send cgsn $1 || return 1

    # AT+CGSN
    # 864640060193826
    # OK

    MODEM_SN=$(echo "$_AT_RES" | awk '/^[0-9]+$/{print $1; exit}')
    [ -n "${MODEM_SN}" ] && _save "sn" "${MODEM_SN}"
}

# 获取模组的厂商/型号/版本/IMEI
function atcmd_get_modem_model()
{
    at_send modem_info $1 || return 1

    # ATI返回值格式:
    # Manufacturer: TD-Tech Ltd.
    # Model: MT5700M-CN
    # Revision: V100R001C00B050
    # IMEI: 356112010004540
    # +GCAP: +CGSM,+DS,+ES
    # OK

    MODEM_MANUFACTURE=$(echo "$_AT_RES" | sed -n 's/^Manufacturer: *//p')
    MODEM_MODEL=$(echo "$_AT_RES" | sed -n 's/^Model: *//p')
    MODEM_REVISION=$(echo "$_AT_RES" | sed -n 's/^Revision: *//p')
    MODEM_IMEI=$(echo "$_AT_RES" | sed -n 's/^IMEI: *//p')

    [ -z "$MODEM_MANUFACTURE" ] && return 1
    [ -z "$MODEM_MODEL" ] && return 1
    [ -z "$MODEM_REVISION" ] && return 1
    [ -z "$MODEM_IMEI" ] && return 1

    _save "manufacture" "${MODEM_MANUFACTURE}"
    _save "model" "${MODEM_MODEL}"
    _save "revision" "${MODEM_REVISION}"
    _save "imei" "${MODEM_IMEI}"

    return 0
}

# 获取SIM卡的ICCID
function atcmd_get_iccid()
{
    at_send iccid $1 || return 1

    # 有sim卡时的返回值
    # ^ICCID: 89860125801058759095
    # OK
    # 无sim卡时的返回值
    # +CME ERROR: 4

    SIM_ICCID=$(echo "$_AT_RES" | sed -n 's/.*\^ICCID: *//p')
    [ -z "$SIM_ICCID" ] && _log "failed to parse ICCID" && return 1
    _log "ICCID: ${SIM_ICCID}"
    _save "iccid" "${SIM_ICCID}"
    # logger -t "NCM" "ifname:${ifname} ${SIM_ICCID}"

    return 0
}

# 获取SIM卡的IMSI
function atcmd_get_imsi()
{
    at_send imsi $1 || return 1

    # 有sim卡时的返回值
    # 230020216666831
    # OK

    SIM_IMSI=$(echo "$_AT_RES" | sed -n '/^[0-9]\{14,15\}$/p')
    [ -z "$SIM_IMSI" ] && _log "failed to parse IMSI" && return 1
    _log "IMSI: ${SIM_IMSI}"
    _save "imsi" "${SIM_IMSI}"
    # logger -t "NCM" "ifname:${ifname} IMSI: ${SIM_IMSI}"

    return 0
}

# 查询5G 锁频/锁小区配置
function atcmd_get_nr_lock()
{
    at_send nrfreqlock_get $1 || return 1
    # _log $_AT_RES   # 已由 _exec_at 统一记录

    # 返回格式 (多行):
    # ^NRFREQLOCK: <operatetype>
    # [<forbidFlag>,<num>]
    # [<band>,<arfcn>,<scstype>,<pci>]
    # ...重复num行...
    # OK

    local operatetype="" forbidFlag="" num=""
    local band="" arfcn="" scstype="" pci=""

    # 用 awk 逐行解析,每行按逗号分隔
    eval $(echo "$_AT_RES" | tr -d '"' | awk '
        BEGIN { op=""; forbid=""; n=0; pc=0; split("", bands); split("", arfcns); split("", scs); split("", pcis) }
        /^\^NRFREQLOCK:/ {
            op = $2
            next
        }
        /^OK/ { next }
        /^$/ { next }
        /^AT/ { next }
        {
            split($1, a, ",")
            # forbidFlag,num 行:逗号分隔为2段且 forbid 尚未赋值
            if (forbid == "" && length(a[2]) > 0 && length(a[3]) == 0) {
                forbid = a[1]
                n = a[2]
                next
            }
            # 锁条目行:band,arfcn,scstype,pci
            pc++
            bands[pc] = a[1]
            arfcns[pc] = a[2]
            if (length(a[3]) > 0) scs[pc] = a[3]
            if (length(a[4]) > 0) pcis[pc] = a[4]
        }
        END {
            printf "operatetype=%s forbidFlag=%s num=%s", (op==""?"0":op), (forbid==""?"0":forbid), (n==""?"0":n)
            printf " band=\""
            for (i=1; i<=pc; i++) printf "%s%s", (i>1?",":""), bands[i]
            printf "\" arfcn=\""
            for (i=1; i<=pc; i++) printf "%s%s", (i>1?",":""), arfcns[i]
            printf "\" scstype=\""
            for (i=1; i<=pc; i++) printf "%s%s", (i>1?",":""), scs[i]
            printf "\" pci=\""
            for (i=1; i<=pc; i++) printf "%s%s", (i>1?",":""), pcis[i]
            printf "\""
        }
    ')

    # 封装成 JSON
    local BAND_JSON=$(echo "$band" | awk -F',' '{printf "["; for(i=1;i<=NF;i++){printf "%s\"%s\"",(i>1?",":""),$i}; printf "]"}')    
    local ARFCN_JSON=$(echo "$arfcn" | awk -F',' '{printf "["; for(i=1;i<=NF;i++){printf "%s\"%s\"",(i>1?",":""),$i}; printf "]"}')    
    local SCSTYPE_JSON=$(echo "$scstype" | awk -F',' '{printf "["; for(i=1;i<=NF;i++){printf "%s\"%s\"",(i>1?",":""),$i}; printf "]"}')    
    local PCI_JSON=$(echo "$pci" | awk -F',' '{printf "["; for(i=1;i<=NF;i++){printf "%s\"%s\"",(i>1?",":""),$i}; printf "]"}')    
    NR_FREQLOCK_JSON=$(printf '{"operatetype":"%s","forbid_flag":"%s","num":"%s","band":%s,"arfcn":%s,"scstype":%s,"pci":%s}' \
        "${operatetype}" "${forbidFlag}" "${num}" \
        "${BAND_JSON:-[]}" "${ARFCN_JSON:-[]}" "${SCSTYPE_JSON:-[]}" "${PCI_JSON:-[]}")

    _save "nrlock_setting" "${NR_FREQLOCK_JSON}"
}

# 解锁5G 频段/PCI小区
function atcmd_nr_unlock()
{
    at_send nr_unlock $1 || return 1

    return 0
}

# 5G锁频点, 必须同时锁频段 不锁PCI小区
function atcmd_nr_arfcn_lock()
{
    local band=$2
    local freq=$3
    local scs=$4

    [ -z "${band}" ] && { _log "band required!" && return 1; }
    [ -z "${freq}" ] && { _log "arfcn required!" && return 1; }
    [ -z "${scs}" ] && { _log "scs required!" && return 1; }

    at_send nr_arfcn_lock $1 band="${band}" freq="${freq}" scs="${scs}" || return 1

    return 0
}

# 5G 锁PCI 必须同时锁频段和频点 
function atcmd_nr_pci_lock()
{
    local forbidFlag=$2     # 0:允许切换与重选 1:不允许
    local band=$3
    local freq=$4
    local scs=$5
    local pcid=$6

    _log "nr_pci_lock forbid:${forbidFlag} band:${band} freq:${freq} scs:${scs} pcid:${pcid}"

    [ -z "${forbidFlag}" ] && { _log "forbidFlag required!" && return 1; }
    [ -z "${band}" ] && { _log "band required!" && return 1; }
    [ -z "${freq}" ] && { _log "arfcn required!" && return 1; }
    [ -z "${scs}" ] && { _log "scs required!" && return 1; }
    [ -z "${pcid}" ] && { _log "pcid required!" && return 1; }

    local band_count=$(echo "$band" | wc -w)
    local freq_count=$(echo "$freq" | wc -w)
    local scs_count=$(echo "$scs" | wc -w)
    local pcid_count=$(echo "$pcid" | wc -w)

    # 如果 band_count freq_count scs_count pcid_count 不相等, 报错并退出
    if [ "$band_count" != "$freq_count" ] || [ "$band_count" != "$scs_count" ] || [ "$band_count" != "$pcid_count" ]; then
        _log "param count mismatch! band:${band_count} freq:${freq_count} scs:${scs_count} pcid:${pcid_count}"
        return 1
    fi

    at_send nr_pci_lock $1 forbid="${forbidFlag}" count="${band_count}" \
        bands="${band// /,}" freqs="${freq// /,}" scs="${scs// /,}" pcids="${pcid// /,}" || return 1

    return 0
}

# 锁5G频段 不锁频点 不锁PCI小区
# 支持同时锁多个频段, 以空格或逗号分隔, 每个频段可带 n/N 前缀(如 "n78 n41" / "78,41")
function atcmd_nr_band_lock()
{
    local band=$2
    local bands=""
    local b=""

    for b in ${band//,/ }; do
        b=${b#n}
        b=${b#N}
        [ -z "${b}" ] && continue
        bands="${bands}${bands:+ }${b}"
    done
    [ -z "${bands}" ] && { _log "band required!" && return 1; }

    local band_count=$(echo "${bands}" | wc -w)
    at_send nr_band_lock $1 count="${band_count}" bands="${bands// /,}" || return 1

    return 0
}

# 锁5G频段/PCI小区
function atcmd_set_nr_lock()
{
    local nr_operatetype=$2
    local forbidFlag=$3
    local nr_pcid=$4
    local nr_band=$5
    local nr_freq=$6
    local nr_scs=$7

    # 将所有参数都输出到日志
    _log "nr_lock op:${nr_operatetype} forbid:${forbidFlag} pcid:${nr_pcid} band:${nr_band} freq:${nr_freq} scs:${nr_scs}"
    [ -z "${nr_operatetype}" ] && { _log "operatetype required!" && return -1; }

    case "$nr_operatetype" in
        0) 
            atcmd_nr_unlock $1
            ;;
        1) 
            atcmd_nr_arfcn_lock $1 "${nr_band}" "${nr_freq}" "${nr_scs}"
            ;;
        2)
            atcmd_nr_pci_lock $1 "${forbidFlag}" "${nr_band}" "${nr_freq}" "${nr_scs}" "${nr_pcid}"
            ;;  
        3)  
            atcmd_nr_band_lock $1 "${nr_band}"
            ;;
    esac

}

#  关闭4G 锁频 锁小区功能
function atcmd_lte_unlock()
{
    at_send lte_unlock $1 || return 1
    
    return 0
} 

# 4G 锁频点
function atcmd_lte_arfcn_lock()
{
    local band=$2
    local freq=$3

    [ -z "${band}" ] && { _log "band required!" && return -1; }
    [ -z "${freq}" ] && { _log "freq required!" && return -1; }

    at_send lte_arfcn_lock $1 band="${band}" freq="${freq}" || return 1

    return 0
}

# 4G 锁小区  支持同时设置多条
function atcmd_lte_pci_lock()
{
    local forbidFlag=$2     # 0:允许切换与重选 1:不允许
    local band=$3
    local freq=$4
    local pcid=$5

    _log "lte_pci_lock forbid:${forbidFlag} band:${band} freq:${freq} pcid:${pcid}"

    [ -z "${forbidFlag}" ] && { _log "forbidFlag required!" && return 1; }
    [ -z "${band}" ] && { _log "band required!" && return 1; }
    [ -z "${freq}" ] && { _log "arfcn required!" && return 1; }
    [ -z "${pcid}" ] && { _log "pcid required!" && return 1; }

    local band_count=$(echo "$band" | wc -w)
    local freq_count=$(echo "$freq" | wc -w)
    local pcid_count=$(echo "$pcid" | wc -w)

    # 如果 band_count freq_count pcid_count 不相等, 报错并退出
    if [ "$band_count" != "$freq_count" ] || [ "$band_count" != "$pcid_count" ]; then
        _log "param count mismatch! band:${band_count} freq:${freq_count} pcid:${pcid_count}"
        return 1
    fi

    at_send lte_pci_lock $1 forbid="${forbidFlag}" count="${band_count}" \
        bands="${band// /,}" freqs="${freq// /,}" pcids="${pcid// /,}" || return 1

    return 0
}

# 4G 锁band 不锁频点 不锁PCI小区
# 支持同时锁多个频段, 以空格或逗号分隔, 每个频段可带 b/B/n/N 前缀(如 "b3 b41" / "3,41")
function atcmd_lte_band_lock()
{
    local band=$2
    local bands=""
    local b=""

    for b in ${band//,/ }; do
        b=${b#b}
        b=${b#B}
        b=${b#n}
        b=${b#N}
        [ -z "${b}" ] && continue
        bands="${bands}${bands:+ }${b}"
    done
    [ -z "${bands}" ] && { _log "band required!" && return -1; }

    local band_count=$(echo "${bands}" | wc -w)
    at_send lte_band_lock $1 count="${band_count}" bands="${bands// /,}" || return 1

    return 0
}

# 优选小区探测文件路径
# 探测结果仅本次运行有效, 保存在tmpfs中, 不写入UCI配置文件
function atcmd_auto_pci_select_file()
{
    # 放在 /tmp/tracker-sim/<ifname> 目录外, 避免 ifdown 清理临时目录时把探测结果删掉
    echo "/tmp/tracker-sim/${ifname}.autoPciSelect"
}

# 读取优选小区探测结果
# 探测未完成时结果为空, 此时不做任何锁小区动作
function atcmd_get_auto_pci_result()
{
    AUTO_NR_PCID="" AUTO_NR_BAND="" AUTO_NR_FREQ="" AUTO_NR_SCS=""
    AUTO_LTE_PCID="" AUTO_LTE_BAND="" AUTO_LTE_FREQ=""

    # 只有开启自动优选小区时才使用结果文件, 避免残留的 autoPciSelect 覆盖手动锁多个小区
    local auto_select=$(uci -q get sim.$ifname.pciAutoSelect)
    if [ "$auto_select" != "1" ] && [ "$auto_select" != "true" ]; then
        return 0
    fi

    local select_file=$(atcmd_auto_pci_select_file)
    [ -f "${select_file}" ] || return 0

    # 新版结果: result.cells 为按稳定性排序后截取的前 N 个小区
    # 按制式拆分成为 atcmd_nr_pci_lock / atcmd_lte_pci_lock 需要的空格分隔列表
    local cells=$(jq -c '.result.cells // empty' "${select_file}" 2>/dev/null)
    if [ -n "${cells}" ] && [ "${cells}" != "[]" ] && [ "${cells}" != "null" ]; then
        AUTO_NR_PCID=$(printf '%s' "${cells}" | jq -r '[.[] | select(.rat == "NR") | .pci // empty] | join(" ")')
        AUTO_NR_BAND=$(printf '%s' "${cells}" | jq -r '[.[] | select(.rat == "NR") | .band // empty] | join(" ")')
        AUTO_NR_FREQ=$(printf '%s' "${cells}" | jq -r '[.[] | select(.rat == "NR") | .arfcn // empty] | join(" ")')
        AUTO_NR_SCS=$(printf '%s' "${cells}" | jq -r '[.[] | select(.rat == "NR") | .scs // empty] | join(" ")')
        AUTO_LTE_PCID=$(printf '%s' "${cells}" | jq -r '[.[] | select(.rat == "LTE") | .pci // empty] | join(" ")')
        AUTO_LTE_BAND=$(printf '%s' "${cells}" | jq -r '[.[] | select(.rat == "LTE") | .band // empty] | join(" ")')
        AUTO_LTE_FREQ=$(printf '%s' "${cells}" | jq -r '[.[] | select(.rat == "LTE") | .arfcn // empty] | join(" ")')
    else
        # 兼容旧版结果文件: result.nr / result.lte 单个对象
        AUTO_NR_PCID=$(jq -r '.result.nr.pci // empty' "${select_file}" 2>/dev/null)
        AUTO_NR_BAND=$(jq -r '.result.nr.band // empty' "${select_file}" 2>/dev/null)
        AUTO_NR_FREQ=$(jq -r '.result.nr.arfcn // empty' "${select_file}" 2>/dev/null)
        AUTO_NR_SCS=$(jq -r '.result.nr.scs // empty' "${select_file}" 2>/dev/null)

        AUTO_LTE_PCID=$(jq -r '.result.lte.pci // empty' "${select_file}" 2>/dev/null)
        AUTO_LTE_BAND=$(jq -r '.result.lte.band // empty' "${select_file}" 2>/dev/null)
        AUTO_LTE_FREQ=$(jq -r '.result.lte.arfcn // empty' "${select_file}" 2>/dev/null)
    fi

    return 0
}

# 查询LTE 锁频 锁小区设置
function atcmd_get_lte_lock()
{
    at_send ltefreqlock_get $1 || return 1
    # _log $_AT_RES   # 已由 _exec_at 统一记录

    # 返回格式 (多行, 同 NR):
    # ^LTEFREQLOCK: <operatetype>
    # [<forbidFlag>,<num>]
    # [<band>,<arfcn>[,<pci>]]
    # ...重复num行...
    # OK

    local operatetype="" forbidFlag="" num=""
    local band="" arfcn="" pci=""

    # 调试日志: 查看_AT_RES原始内容
    local lte_lines=$(echo "$_AT_RES" | wc -l)
    # _log "lte_res lines:${lte_lines} raw:[$(echo "$_AT_RES" | tr '\n' '|')]"

    eval $(echo "$_AT_RES" | tr -d '"' | awk '
        BEGIN { op=""; forbid=""; n=0; pc=0; split("", bands); split("", arfcns); split("", pcis) }
        /^\^LTEFREQLOCK:/ {
            op = $2
            next
        }
        /^OK/ { next }
        /^$/ { next }
        /^AT/ { next }
        {
            split($1, a, ",")
            # forbidFlag,num 行:逗号分隔为2段且 forbid 尚未赋值
            if (forbid == "" && length(a[2]) > 0 && length(a[3]) == 0) {
                forbid = a[1]
                n = a[2]
                next
            }
            # 锁条目行:band,arfcn[,pci]
            pc++
            bands[pc] = a[1]
            arfcns[pc] = a[2]
            if (length(a[3]) > 0) pcis[pc] = a[3]
        }
        END {
            printf "operatetype=%s forbidFlag=%s num=%s", (op==""?"0":op), (forbid==""?"0":forbid), (n==""?"0":n)
            printf " band=\""
            for (i=1; i<=pc; i++) printf "%s%s", (i>1?",":""), bands[i]
            printf "\" arfcn=\""
            for (i=1; i<=pc; i++) printf "%s%s", (i>1?",":""), arfcns[i]
            printf "\" pci=\""
            for (i=1; i<=pc; i++) printf "%s%s", (i>1?",":""), pcis[i]
            printf "\""
        }
    ')

    # 封装成 JSON
    local BAND_JSON=$(echo "$band" | awk -F',' '{printf "["; for(i=1;i<=NF;i++){printf "%s\"%s\"",(i>1?",":""),$i}; printf "]"}')    
    local ARFCN_JSON=$(echo "$arfcn" | awk -F',' '{printf "["; for(i=1;i<=NF;i++){printf "%s\"%s\"",(i>1?",":""),$i}; printf "]"}')
    local PCI_JSON=$(echo "$pci" | awk -F',' '{printf "["; for(i=1;i<=NF;i++){printf "%s\"%s\"",(i>1?",":""),$i}; printf "]"}')    
    LTE_FREQLOCK_JSON=$(printf '{"operatetype":"%s","forbid_flag":"%s","num":"%s","band":%s,"arfcn":%s,"pci":%s}' \
        "${operatetype}" "${forbidFlag}" "${num}" \
        "${BAND_JSON:-[]}" "${ARFCN_JSON:-[]}" "${PCI_JSON:-[]}")

    _save "ltelock_setting" "${LTE_FREQLOCK_JSON}"
}

# 锁LTE频段/PCI小区
function atcmd_set_lte_lock()
{
    local lte_operatetype=$2
    local forbidFlag=$3
    local pcid=$4
    local band=$5
    local freq=$6

    [ -z "${lte_operatetype}" ] && { _log "operatetype required!" && return 1; }

    case "$lte_operatetype" in
        0) 
            atcmd_lte_unlock $1
            ;;
        1) 
            atcmd_lte_arfcn_lock $1 "${band}" "${freq}"
            ;;
        2)
            atcmd_lte_pci_lock $1 "${forbidFlag}" "${band}" "${freq}" "${pcid}"
            ;;  
        3)
            atcmd_lte_band_lock $1 "${band}"
            ;;
    esac

    return 0
}

# 飞行模式开
function atcmd_set_airplane_on()
{
    at_send cfun_off $1 || return 1

    return 0
}

# 飞行模式关
function atcmd_set_airplane_off()
{
    at_send cfun_on $1 || return 1

    return 0
}

# 复位模组: 硬件没有把SIM检测脚接到模组, 热插拔后模组无法重新识别SIM卡,
# 只有复位让模组重启并重新初始化, 才能看到新插入的卡
function atcmd_reset()
{
    local ttyUSB=$1
    [ -z "${ttyUSB}" ] && return 1

    _log "ifname:${ifname} reset modem by AT^RESET on ${ttyUSB}"

    # AT^RESET 后模组立即重启, 不会返回OK, 不能用返回值判断是否成功
    at_send reset "${ttyUSB}"

    return 0
}

# 拨号
function atcmd_stick_connect()
{
    # 等待附网成功后才能进行拨号
    local tries=0
    local max=30
    local stat=""

    while [ "$tries" -lt "$max" ]; do
        # +CGATT: <state>  1-已附着(PS域可用), 0-未附着
        if at_send cgatt $1; then
            stat=$(echo "$_AT_RES" | awk -F'[^0-9]+' '/\+CGATT:/{print $2; exit}')
            [ "x${stat}" == "x1" ] && break
        else
            # 模组不支持CGATT查询时无法判断附网状态, 跳过等待直接拨号
            _log "CGATT query unsupported, skip attach wait"
            stat="1"
            break
        fi

        tries=$((tries+1))
        sleep 1
    done

    case "$stat" in
        1)  _log "attached after ${tries}s, start to dial" ;;
        *)  _log "not attached after ${max}s, abort dial"
            return 1 ;;
    esac

    at_send ndisdup_up $1 || return 1

    return 0
}

# 断开连接
function atcmd_disconnect()
{
    at_send ndisdup_down $1 || return 1
    _log "ifname:${ifname} AT^NDISDUP=1,0"

    return 0
}

# 等待指定 CID 的 PDP 上下文真正激活(cid=any 表示任意一个上下文激活即可)
# 模组内部 DHCP 与 PDP 无关: 未插卡/未激活时仍会分配地址, 因此必须以 PDP 状态为准
function atcmd_wait_pdp_active()
{
    local cid="$1"
    local tty="$2"
    local tries=0
    local max=15
    local stat=""
    local cgact_fail=0

    while [ "$tries" -lt "$max" ]; do
        # +CGACT: <cid>,<state>  1-已激活
        if at_send cgact "$tty"; then
            cgact_fail=0
            if [ "${cid}" = "any" ]; then
                stat=$(echo "$_AT_RES" | awk -F'[,: ]+' '
                    /\+CGACT:/{for (i = 2; i < NF; i += 2) if ($(i + 1) == 1) {print 1; exit}}' | head -n 1)
            else
                stat=$(echo "$_AT_RES" | awk -v cid="$cid" -F'[,: ]+' '
                    /\+CGACT:/{for (i = 2; i < NF; i += 2) if ($i == cid) print $(i + 1)}' | head -n 1)
            fi
            [ "x${stat}" == "x1" ] && return 0
        else
            # 连续失败说明模组不支持该查询: 无法判断PDP状态, 直接放行, 避免空等到超时导致拨号失败
            cgact_fail=$((cgact_fail+1))
            if [ "$cgact_fail" -ge 2 ]; then
                _log "CGACT query unsupported, skip pdp check"
                return 0
            fi
        fi

        tries=$((tries+1))
        sleep 1
    done

    if [ "${cid}" = "any" ]; then
        _log "pdp not active after ${max}s"
    else
        _log "CID ${cid} pdp not active after ${max}s"
    fi
    return 1
}

# 使用PDP上下文8拨号
function atcmd_connect_cid8()
{
    # 等待附网成功后才能进行拨号
    local tries=0
    local max=30
    local stat=""
    local query_fail=0

    while [ "$tries" -lt "$max" ]; do
        # +CGATT: <state>  1-已附着(PS域可用), 0-未附着
        if at_send cgatt $1; then
            query_fail=0
            stat=$(echo "$_AT_RES" | awk -F'[^0-9]+' '/\+CGATT:/{print $2; exit}')
            [ "x${stat}" == "x1" ] && break
        else
            # 查询失败不能当作已附着: 连续失败说明无法判断附网状态, 直接判拨号失败
            query_fail=$((query_fail+1))
            if [ "$query_fail" -ge 3 ]; then
                _log "CGATT query failed ${query_fail} times, abort dial"
                return 1
            fi
        fi

        tries=$((tries+1))
        sleep 1
    done

    case "$stat" in
        1)  _log "attached after ${tries}s, start to dial" ;;
        *)  _log "not attached after ${max}s, abort dial"
            return 1 ;;
    esac

    # NDISDUP 返回 ERROR 时可能只是上下文已激活, 因此不直接判失败, 统一由 PDP 状态校验决定
    at_send ndisdup_cid8_up $1 || _log "NDISDUP returned error, verify pdp state"

    atcmd_wait_pdp_active 8 $1 || return 1

    return 0
}

# SIM卡状态
function atcmd_get_sim_status_realtime()
{
    # <CR><LF>^SIMSQ: <mode>,<sim_status><CR><LF>
    # mode:0-关闭SIM卡状态主动上报; 1-使能SIM卡状态主动上报
    # 0: 卡不在位 SIM not Inserted
    # 1: 卡已插入 SIM Inserted
    # 2: 卡被锁 SIM PIN/PUK locked
    # 3: SIMLOCK 锁定(暂不支持上报)
    # 10: 卡文件正在初始化 SIM Initializing
    # 11: 卡初始化完成 (可接入网络)SIM Initialized (Network service available)
    # 12: 卡初始化完成 (短信和电话本可以接入)SIM Ready (PBM and SMS access)
    # 98: 卡物理失效 (PUK锁死或者卡物理    失效)
    # 99: 卡移除 SIM removed
    # 100: 卡错误(初始化过程中,卡失败)

    at_send sim_status $1 || return 1

    CPIN_TEXT=$(echo "$_AT_RES" | awk -F'[,:]+' '/\^SIMSQ:/{
        mode=$2
        sim_status=$3
        
        # 转换 sim_status 为可读文本
        if(sim_status=="0") status_text="SIM not Inserted"
        else if(sim_status=="1") status_text="SIM Inserted"
        else if(sim_status=="2") status_text="SIM PIN/PUK locked"
        else if(sim_status=="3") status_text="SIMLOCK"
        else if(sim_status=="10") status_text="SIM Initializing"
        else if(sim_status=="11") status_text="SIM Initialized (Network service available)"
        else if(sim_status=="12") status_text="SIM Ready (PBM and SMS access)"
        else if(sim_status=="98") status_text="卡物理失效(PUK锁死或者卡物理失效)"
        else if(sim_status=="99") status_text="SIM removed"
        else if(sim_status=="100") status_text="卡错误(初始化过程中,卡失败)"
        else status_text=sim_status
        
        printf "%s", status_text
    }')

    SIM_STATUS="$CPIN_TEXT"
    _save "sim_status" "${SIM_STATUS}"
    # logger -t "NCM" "ifname:${ifname} ${SIM_STATUS}"
}

# 5G Core注册状态, 即终端在 5G 核心网 的注册状态
function atcmd_get_sim_5GCore_realtime()
{
    # +C5GREG: <n>,<stat>[,[<tac>],[<ci>],[<AcT>],...]
    # n: 0:禁止+C5GREG的主动上报; 1:使能+C5GREG: <stat>的主动上报; 2: 更详细的上报信息
    # stat: 0-未注册 1-已注册本地网 2-未注册但正在搜索 3-注册被拒绝 5-已注册漫游网 8:只允许紧急呼救
    # tac: 位置区码 (16 进制)
    # ci: 小区 ID(16 进制)
    # AcT: 接入技术 10:EUTRAN-5GC 11:NR-5GC

    at_send c5greg $1 || return 1

    C5GREG_JSON=$(echo "$_AT_RES" | awk -F'[,: ]+' '/\+C5GREG:/{
        n=$2
        stat=$3
        tac=$4
        ci=$5
        act=$6
        
        # 转换 stat 为可读文本
        if(stat=="0") stat_text="未注册"
        else if(stat=="1") stat_text="已注册本地网"
        else if(stat=="2") stat_text="未注册但正在搜索"
        else if(stat=="3") stat_text="注册被拒绝"
        else if(stat=="5") stat_text="已注册漫游网"
        else if(stat=="8") stat_text="只允许紧急呼救"
        else stat_text=stat
        
        # 转换 act 为可读文本
        if(act=="10") act_text="EUTRAN-5GC"
        else if(act=="11") act_text="NR-5GC"
        else act_text=act

        # 去除多余双引号
        gsub(/"/, "", ci)
        gsub(/"/, "", tac)
        
        printf "{\"n\":\"%s\",\"stat\":\"%s\",\"tac\":\"%s\",\"ci\":\"%s\",\"act\":\"%s\"}", n,stat_text,tac,ci,act_text
    }')

    local ts=$(date "+%Y-%m-%d %H:%M:%S")

    # root@MP-Router:/tmp/tracker-sim/sim1# cat C5GREG 
    # {
    # "timestamp": "08:49:03",                # 更新时间戳
    # "n": "2",                               # 主动上报状态, 0-禁止主动上报; 1 - 使能主动上报; 2-使能部分信息的主动上报
    # "stat": "已注册本地网",                   # 附网状态
    # "tac": "59090A",                        # 位置码信息  
    # "ci": "0000000592E60002",               # 小区信息
    # "act": "NR-5GC"                         # 网络接入技术: EUTRAN-5GC / NR-5GC
    # }

    C5GREG_JSON=$(echo "$C5GREG_JSON" | sed "s/^{/{\"timestamp\":\"${ts}\",/")
    SIM_C5GREG="$C5GREG_JSON"
    _save "C5GREG" "${SIM_C5GREG}"
}

# EPS域注册状态,即LTE注册状态
function atcmd_get_sim_EREG_realtime()
{
    # <CR><LF>+CEREG: <n>,<stat>[,<lac>,<ci>[,<AcT>]]<CR><LF>
    # n: 0-关闭主动上报 1-开启stat主动上报 2-上报完整信息
    # stat: 0-未注册 1-已注册本地网 2-未注册但正在搜索 3-注册被拒绝 4-未知原因 5-已注册漫游网
    # lac: 位置码信息,四个字符,16进制表示。(例:“00C3”＝10进制的195)
    # ci: 小区信息,八个字符,16进制表示
    # AcT: 整型值,当前网络的接入技术 0-GSM 1-GSM Compact 2-UTRAN 3-GSM w/EGPRS 4-UTRAN w/HSDPA 5-UTRAN w/HSUPA 6-UTRAN w/HSDPA 和HSUPA 7-E-UTRAN 10-EUTRAN-5GC 11-NR-5GC

    at_send cereg $1 || return 1

    CEREG_JSON=$(echo "$_AT_RES" | awk -F'[,: ]+' '/\+CEREG:/{
        n=$2
        stat=$3
        lac=$4
        ci=$5
        act=$6
        
        # 转换 stat 为可读文本
        if(stat=="0") stat_text="未注册"
        else if(stat=="1") stat_text="已注册本地网"
        else if(stat=="2") stat_text="未注册但正在搜索"
        else if(stat=="3") stat_text="注册被拒绝"
        else if(stat=="4") stat_text="未知原因"
        else if(stat=="5") stat_text="已注册漫游网"
        else stat_text=stat
        
        # 转换 act 为可读文本
        if(act=="0") act_text="GSM"
        else if(act=="1") act_text="GSM Compact"
        else if(act=="2") act_text="UTRAN"
        else if(act=="3") act_text="GSM w/EGPRS"
        else if(act=="4") act_text="UTRAN w/HSDPA"
        else if(act=="5") act_text="UTRAN w/HSUPA"
        else if(act=="6") act_text="UTRAN w/HSDPA 和HSUPA"
        else if(act=="7") act_text="E-UTRAN"
        else if(act=="10") act_text="EUTRAN-5GC"
        else if(act=="11") act_text="NR-5GC"
        else act_text=act
        
        if (ci=="") ci_json="\"\""
        else ci_json=ci

        if (lac=="") lac_json="\"\""
        else lac_json=lac

        printf "{\"n\":\"%s\",\"stat\":\"%s\",\"lac\":%s,\"ci\":%s,\"act\":\"%s\"}", n,stat_text,lac_json,ci_json,act_text
    }')

    SIM_CREG="$CEREG_JSON"
    local ts=$(date "+%Y-%m-%d %H:%M:%S")
    CEREG_JSON=$(echo "$CEREG_JSON" | sed "s/^{/{\"timestamp\":\"${ts}\",/")
    SIM_CREG="$CEREG_JSON"
    _save "CLTEREG" "${SIM_CREG}"
}

# LTE/NR工作频率查询,当前小区的频率信息
function atcmd_get_sim_freq_realtime()
{
    # AT^HFREQINFO?
    # <CR><LF>^HFREQINFO:<n>,<sysmode>,
    # <band_class1>,<dl_fcn1>,<dl_freq1><dl_bw1>,<ul_fcn1>,<ul_freq1>,<ul_bw1>,
    # [<band_class2>,<dl_fcn2>,<dl_freq2><dl_bw2>,<ul_fcn2>,<ul_freq2>,<ul_bw2>,
    # [<band_class3>,<dl_fcn3>,<dl_freq3><dl_bw3>,<ul_fcn3>,<ul_freq3>,<ul_bw3>,
    # [<band_class4>,<dl_fcn4>,<dl_freq4><dl_bw4>,<ul_fcn4>,<ul_freq4>,<ul_bw4>]]
    # ]<CR><LF>
    # <CR><LF>OK<CR><LF>

    at_send hfreqinfo $1 || return 1

    HFREQINFO_JSON=$(echo "$_AT_RES" | awk '
        /\^HFREQINFO:/ {
            line=$0
            sub(/.*\^HFREQINFO:[ ]*/, "", line)
            gsub(/,/, " ", line)
            gsub(/[[:space:]]+/, " ", line)
            n=split(line, a, " ")
            if (n < 2) next

            i=1
            nval=a[i++]
            sysmode=a[i++]

            bands=""
            first=1
            while (i + 6 <= n) {
                band_class=a[i++]
                dl_fcn=a[i++]
                dl_freq=a[i++]
                dl_bw=a[i++]
                ul_fcn=a[i++]
                ul_freq=a[i++]
                ul_bw=a[i++]

                if (band_class == "") break
                if (!first) bands=bands ","
                bands=bands sprintf("{\"band_class\":\"%s\",\"dl_fcn\":\"%s\",\"dl_freq\":\"%s\",\"dl_bw\":\"%s\",\"ul_fcn\":\"%s\",\"ul_freq\":\"%s\",\"ul_bw\":\"%s\"}", band_class, dl_fcn, dl_freq, dl_bw, ul_fcn, ul_freq, ul_bw)
                first=0
            }

            printf "{\"n\":\"%s\",\"sysmode\":\"%s\",\"bands\":[%s]}", nval, sysmode, bands
            exit
        }')

    SIM_FREQ="$HFREQINFO_JSON"
    local ts=$(date "+%Y-%m-%d %H:%M:%S")
    HFREQINFO_JSON=$(echo "$HFREQINFO_JSON" | sed "s/^{/{\"timestamp\":\"${ts}\",/")
    SIM_FREQ="$HFREQINFO_JSON"
    _save "freq" "${SIM_FREQ}"
}

# 当前驻留小区信息
function atcmd_get_sim_monsc_realtime()
{
    # 基础信息
    local RAT="" 
    local MCC="" 
    local MNC=""
    # NR特有信息
    local NR_CELL_ID=""
    local NR_ARFCN=""
    local NR_SCS=""
    local NR_PCI=""
    local NR_TAC=""
    local NR_RSRP=""
    local NR_RSRQ=""
    local NR_SINR=""
    # LTE特有信息
    local LTE_CELL_ID=""
    local LTE_ARFCN=""
    local LTE_PCI=""
    local LTE_TAC=""
    local LTE_RSRP=""
    local LTE_RSRQ=""
    local LTE_RSSI=""
    # WCDMA特有信息
    local WCDMA_ARFCN=""
    local WCDMA_PCS=""
    local WCDMA_CELL_ID=""
    local WCDMA_LAC=""
    local WCDMA_RSCP=""
    local WCDMA_RXLEV=""
    local WCDMA_ECNO=""
    local WCDMA_DRX=""
    local WCDMA_URA=""
    # 查询当前驻留小区的参数值 AT^MONSC
    local NSA=""

    at_send monsc $1 || return 1

    # NSA时会同时返回NR和LTE的驻网信息, 需特殊处理
    echo "$_AT_RES" | grep -q '^MONSC:.*NR' && echo "$_AT_RES" | grep -q '^MONSC:.*LTE' && NSA="yes"
    if [ x"${NSA}" == x"yes" ]; then
        RAT="NSA"
    else
        RAT=$(echo "$_AT_RES" | awk -F'[ ,]' '/\^MONSC:/{print $2}')
    fi

    # 不同网络制式, 返回的数据格式不同
    case "$RAT" in
        "NR")
            # ^MONSC: <RAT>,<MCC>,<MNC>,<ARFCN-NR>,<SCS>,<Cell_ID>,<PCI>,<TAC>,<RSRP>,<RSRQ>,<SINR> OK
            eval $(echo "$_AT_RES" | awk -F'[,: ]+' '/MONSC/{printf "RAT=%s MCC=%s MNC=%s NR_ARFCN=%s NR_SCS=%s NR_CELL_ID=%s NR_PCI=%s NR_TAC=%s NR_RSRP=%s NR_RSRQ=%s NR_SINR=%s",$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12}')
            RAT="NR/SA"
            ;;
        "LTE")
            # ^MONSC: <RAT>,<MCC>,<MNC>,<ARFCN>,<Cell_ID>,<PCI>,<TAC>,<RSRP>,<RSRQ>,<RSSI>
            # ^MONSC: LTE,460,11,1750,B26F9B2,DF,5D63,-91,-14,-56 OK
            eval $(echo "$_AT_RES" | awk -F'[,: ]+' '/MONSC/{printf "RAT=%s MCC=%s MNC=%s LTE_ARFCN=%s LTE_CELL_ID=%s LTE_PCI=%s LTE_TAC=%s LTE_RSRP=%s LTE_RSRQ=%s LTE_RSSI=%s",$2,$3,$4,$5,$6,$7,$8,$9,$10,$11}')
            RAT="LTE"
            # echo "RAT=${RAT} MCC=${MCC} MNC=${MNC} LTE_ARFCN=${LTE_ARFCN} LTE_CELL_ID=${LTE_CELL_ID} LTE_PCI=${LTE_PCI} LTE_TAC=${LTE_TAC} LTE_RSRP=${LTE_RSRP} LTE_RSRQ=${LTE_RSRQ} LTE_RSSI=${LTE_RSSI}"
            ;;
        "WCDMA")
            # ^MONSC: <RAT>,<MCC>,<MNC>,<ARFCN>,<PSC>,<Cell_ID>,<LAC>,<RSCP>,<RXLEV>,<EC/N0>,<DRX>,<URA>
            eval $(echo "$_AT_RES" | awk -F'[,: ]+' '/MONSC/{printf "RAT=%s MCC=%s MNC=%s WCDMA_ARFCN=%s WCDMA_PCS=%s WCDMA_CELL_ID=%s LAC=%s RSCP=%s RXLEV=%s ECNO=%s DRX=%s URA=%s",$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13}')
            RAT="WCDMA"
            ;;
        "NSA")
            # ^MONSC: NR,<MCC>,<MNC>,<ARFCN-NR>,<SCS>,<Cell_ID>,<PCI>,<TAC>,<RSRP>,<RSRQ>,<SINR>
            # ^MONSC: LTE,<MCC>,<MNC>,<ARFCN>,<Cell_ID>,<PCI>,<TAC>,<RSRP>,<RSRQ>,<RSSI>
            NR_LINE=$(echo "$_AT_RES" | awk '/\^MONSC:.*NR/{print; exit}')
            LTE_LINE=$(echo "$_AT_RES" | awk '/\^MONSC:.*LTE/{print; exit}')
            eval $(echo "$NR_LINE"  | awk -F'[,: ]+' '/MONSC/{printf "MCC=%s MNC=%s NR_ARFCN=%s NR_SCS=%s NR_CELL_ID=%s NR_PCI=%s NR_TAC=%s NR_RSRP=%s NR_RSRQ=%s NR_SINR=%s",$3,$4,$5,$6,$7,$8,$9,$10,$11,$12}')
            eval $(echo "$LTE_LINE" | awk -F'[,: ]+' '/MONSC/{printf "LTE_MCC=%s LTE_MNC=%s LTE_ARFCN=%s LTE_CELL_ID=%s LTE_PCI=%s LTE_TAC=%s LTE_RSRP=%s LTE_RSRQ=%s LTE_RSSI=%s",$3,$4,$5,$6,$7,$8,$9,$10,$11}')
            RAT="NR/NSA"
            ;;
    esac

    # 未驻留到小区时,尝试从IMSI中获取运营商信息
    T=$(echo "$_AT_RES" | awk '/CIMI:/{gsub(/.*CIMI[ ]*:[ ]*/,"");gsub(/"/,"");print $0}')
    [ -n "$T" ] && MCC=$(echo "$T" | cut -c1-3) && MNC=$(echo "$T" | cut -c4-5)

    # 拼装成JSON
    case "$RAT" in
        "NR/SA")
            SIM_MONSC=$(printf '{"rat":"%s","mcc":"%s","mnc":"%s","cell":{"type":"nr","arfcn":"%s","scs":"%s","cell_id":"%s","pci":"%s","tac":"%s","rsrp":"%s","rsrq":"%s","sinr":"%s"}}' \
                "$RAT" "$MCC" "$MNC" "$NR_ARFCN" "$NR_SCS" "$NR_CELL_ID" "$NR_PCI" "$NR_TAC" "$NR_RSRP" "$NR_RSRQ" "$NR_SINR")
            ;;
        "LTE")
            SIM_MONSC=$(printf '{"rat":"%s","mcc":"%s","mnc":"%s","cell":{"type":"lte","arfcn":"%s","cell_id":"%s","pci":"%s","tac":"%s","rsrp":"%s","rsrq":"%s","rssi":"%s"}}' \
                "$RAT" "$MCC" "$MNC" "$LTE_ARFCN" "$LTE_CELL_ID" "$LTE_PCI" "$LTE_TAC" "$LTE_RSRP" "$LTE_RSRQ" "$LTE_RSSI")
            ;;
        "WCDMA")
            SIM_MONSC=$(printf '{"rat":"%s","mcc":"%s","mnc":"%s","cell":{"type":"wcdma","arfcn":"%s","psc":"%s","cell_id":"%s","lac":"%s","rscp":"%s","rxlev":"%s","ecno":"%s","drx":"%s","ura":"%s"}}' \
                "$RAT" "$MCC" "$MNC" "$WCDMA_ARFCN" "$WCDMA_PCS" "$WCDMA_CELL_ID" "$LAC" "$RSCP" "$RXLEV" "$ECNO" "$DRX" "$URA")
            ;;
        "NR/NSA")
            SIM_MONSC=$(printf '{"rat":"%s","mcc":"%s","mnc":"%s","nr_cell":{"arfcn":"%s","scs":"%s","cell_id":"%s","pci":"%s","tac":"%s","rsrp":"%s","rsrq":"%s","sinr":"%s"},"lte_cell":{"mcc":"%s","mnc":"%s","arfcn":"%s","cell_id":"%s","pci":"%s","tac":"%s","rsrp":"%s","rsrq":"%s","rssi":"%s"}}' \
                "$RAT" "$MCC" "$MNC" \
                "$NR_ARFCN" "$NR_SCS" "$NR_CELL_ID" "$NR_PCI" "$NR_TAC" "$NR_RSRP" "$NR_RSRQ" "$NR_SINR" \
                "$LTE_MCC" "$LTE_MNC" "$LTE_ARFCN" "$LTE_CELL_ID" "$LTE_PCI" "$LTE_TAC" "$LTE_RSRP" "$LTE_RSRQ" "$LTE_RSSI")
            ;;
        *)
            SIM_MONSC="{}"
            ;;
    esac

    local ts=$(date "+%Y-%m-%d %H:%M:%S")
    SIM_MONSC=$(echo "$SIM_MONSC" | sed "s/^{/{\"timestamp\":\"${ts}\",/")
    _save "monsc" "${SIM_MONSC}"

    return 0
}

# 相邻小区信息
function atcmd_get_sim_monnc_realtime()
{
    at_send monnc $1 || return 1

    # 格式: ^MONNC: <RAT>[,<cell_paras>]
    # 每种 RAT 可能有多行 (GSM最多6个, WCDMA/LTE/NR最多16个)
    # GSM:   ^MONNC: GSM,<BAND>,<ARFCN>,<BSIC>,<Cell_ID>,<LAC>,<RXLEV>
    # WCDMA: ^MONNC: WCDMA,<ARFCN>,<PSC>,<RSCP>,<EC/N0>
    # LTE:   ^MONNC: LTE,<ARFCN>,<PCI>,<RSRP>,<RSRQ>,<RXLEV>
    # NR:    ^MONNC: NR,<ARFCN-NR>,<PCI>,<RSRP>,<RSRQ>,<SINR>
    # NONE:  ^MONNC: NONE

    # GSM 相邻小区: BAND,ARFCN,BSIC,Cell_ID,LAC,RXLEV
    NC_GSM=$(echo "$_AT_RES" | awk -F'[ ,]+' '/\^MONNC:.*GSM/{printf "%s,%s,%s,%s,%s,%s\n",$3,$4,$5,$6,$7,$8}')

    # WCDMA 相邻小区: ARFCN,PSC,RSCP,ECNO
    NC_WCDMA=$(echo "$_AT_RES" | awk -F'[ ,]+' '/\^MONNC:.*WCDMA/{printf "%s,%s,%s,%s\n",$3,$4,$5,$6}')

    # LTE 相邻小区: ARFCN,PCI,RSRP,RSRQ,RXLEV
    NC_LTE=$(echo "$_AT_RES" | awk -F'[ ,]+' '/\^MONNC:.*LTE/{printf "%s,%s,%s,%s,%s\n",$3,$4,$5,$6,$7}')

    # NR 相邻小区: ARFCN,PCI,RSRP,RSRQ,SINR
    NC_NR=$(echo "$_AT_RES" | awk -F'[ ,]+' '/\^MONNC:.*NR/{printf "%s,%s,%s,%s,%s\n",$3,$4,$5,$6,$7}')

    # NONE: 无相邻小区
    echo "$_AT_RES" | grep -q '^\^MONNC: NONE' && NC_GSM="" && NC_WCDMA="" && NC_LTE="" && NC_NR=""

    # echo "NC_GSM=${NC_GSM}"
    # echo "NC_WCDMA=${NC_WCDMA}"
    # echo "NC_LTE=${NC_LTE}"
    # echo "NC_NR=${NC_NR}"

    # 封装成 JSON
    NC_GSM_JSON=$(echo "$NC_GSM" | awk -F',' 'NF>=6{printf "%s{\"band\":\"%s\",\"arfcn\":\"%s\",\"bsic\":\"%s\",\"cell_id\":\"%s\",\"lac\":\"%s\",\"rxlev\":\"%s\"}", (NR>1?",":""),$1,$2,$3,$4,$5,$6}' | awk 'BEGIN{printf "["} {printf "%s",$0} END{printf "]"}')
    NC_WCDMA_JSON=$(echo "$NC_WCDMA" | awk -F',' 'NF>=4{printf "%s{\"arfcn\":\"%s\",\"psc\":\"%s\",\"rscp\":\"%s\",\"ecno\":\"%s\"}", (NR>1?",":""),$1,$2,$3,$4}' | awk 'BEGIN{printf "["} {printf "%s",$0} END{printf "]"}')
    NC_LTE_JSON=$(echo "$NC_LTE" | awk -F',' 'NF>=5{printf "%s{\"arfcn\":\"%s\",\"pci\":\"%s\",\"rsrp\":\"%s\",\"rsrq\":\"%s\",\"rxlev\":\"%s\"}", (NR>1?",":""),$1,$2,$3,$4,$5}' | awk 'BEGIN{printf "["} {printf "%s",$0} END{printf "]"}')
    NC_NR_JSON=$(echo "$NC_NR" | awk -F',' 'NF>=5{printf "%s{\"arfcn\":\"%s\",\"pci\":\"%s\",\"rsrp\":\"%s\",\"rsrq\":\"%s\",\"sinr\":\"%s\"}", (NR>1?",":""),$1,$2,$3,$4,$5}' | awk 'BEGIN{printf "["} {printf "%s",$0} END{printf "]"}')

    # 封装成一个整体大的JSON
    SIM_MONNC=$(printf '{"gsm":%s,"wcdma":%s,"lte":%s,"nr":%s}' \
        "$NC_GSM_JSON" "$NC_WCDMA_JSON" "$NC_LTE_JSON" "$NC_NR_JSON")
    local ts=$(date "+%Y-%m-%d %H:%M:%S")
    SIM_MONNC=$(echo "$SIM_MONNC" | sed "s/^{/{\"timestamp\":\"${ts}\",/")
    _save "monnc" "${SIM_MONNC}"
}

# 查询PDP上下文实际使用的IP地址
function atcmd_get_addr()
{
    at_send cgpaddr $1 || return 1

    # AT+CGPADDR=1
    # +CGPADDR: 1,"10.130.211.28","36.8.132.13.110.0.125.201.24.187.158.93.237.218.64.128"
    # OK
    # 解析IPv4
    SIM_IPv4=$(echo "$_AT_RES" | awk -F'"' '/\+CGPADDR:/{print $2}')
    [ -z "$SIM_IPv4" ] && _log "failed to parse IPv4 from AT+CGPADDR" && return 1

    # 解析IPv6 (点分十进制 -> 冒号十六进制)
    local ipv6_decimal=$(echo "$_AT_RES" | awk -F'"' '/\+CGPADDR:/{print $4}')
    if [ -n "$ipv6_decimal" ]; then
        SIM_IPv6=$(echo "$ipv6_decimal" | awk -F'.' '{
            for (i=1; i<=NF; i++) {
                hex = sprintf("%02x", $i)
                printf "%s%s", hex, (i%2==0 ? (i<NF ? ":" : "") : "")
            }
        }')
    fi

    _save "IPv4" "${SIM_IPv4:-}"
    _save "IPv6" "${SIM_IPv6:-}"

    return 0
}

# 查询信号强度
function atcmd_HCSQ()
{
    at_send hcsq $1 || return 1

    # ^HCSQ: "WCDMA",30,30,58
    # ^HCSQ: "LTE",45,60,150,30
    # ^HCSQ: "NR",85,200,30
    # ^HCSQ: "NOSERVICE"

    local sysmode="" rssi="" rsrp="" sinr="" rsrq="" rscp="" ecio=""

    sysmode=$(echo "$_AT_RES" | awk -F'[," ]+' '/\^HCSQ:/{gsub(/"/,"",$2); print $2; exit}')
    [ -z "$sysmode" ] && { _log "failed to parse HCSQ sysmode"; return 1; }

    if [ "$sysmode" = "NOSERVICE" ]; then
        SIM_HCSQ='{"sysmode":"NOSERVICE"}'
        _save "hcsq" "${SIM_HCSQ}"
        return 0
    fi

    # 根据 sysmode 解析各参数
    case "$sysmode" in
        "GSM")
            rssi=$(echo "$_AT_RES" | awk -F'[," ]+' '/\^HCSQ:/{print $3}')
            ;;
        "WCDMA")
            rssi=$(echo "$_AT_RES" | awk -F'[," ]+' '/\^HCSQ:/{print $3}')
            rscp=$(echo "$_AT_RES" | awk -F'[," ]+' '/\^HCSQ:/{print $4}')
            ecio=$(echo "$_AT_RES" | awk -F'[," ]+' '/\^HCSQ:/{print $5}')
            ;;
        "LTE")
            rssi=$(echo "$_AT_RES" | awk -F'[," ]+' '/\^HCSQ:/{print $3}')
            rsrp=$(echo "$_AT_RES" | awk -F'[," ]+' '/\^HCSQ:/{print $4}')
            sinr=$(echo "$_AT_RES" | awk -F'[," ]+' '/\^HCSQ:/{print $5}')
            rsrq=$(echo "$_AT_RES" | awk -F'[," ]+' '/\^HCSQ:/{print $6}')
            ;;
        "NR")
            rsrp=$(echo "$_AT_RES" | awk -F'[," ]+' '/\^HCSQ:/{print $3}')
            sinr=$(echo "$_AT_RES" | awk -F'[," ]+' '/\^HCSQ:/{print $4}')
            rsrq=$(echo "$_AT_RES" | awk -F'[," ]+' '/\^HCSQ:/{print $5}')
            ;;
    esac

    # 索引值 -> dBm/dB 近似值转换
    # RSSI: 0=-121dBm, 96=-25dBm, 255=unknown
    _rssi_to_dbm() {
        local v="$1"
        [ -z "$v" ] || [ "$v" = "255" ] && { echo "null"; return; }
        echo "$(( v - 121 ))"
    }
    # RSRP: 0=-141dBm, 97=-44dBm, 255=unknown
    _rsrp_to_dbm() {
        local v="$1"
        [ -z "$v" ] || [ "$v" = "255" ] && { echo "null"; return; }
        echo "$(( v - 141 ))"
    }
    # SINR: 0=-20dB, 251=30dB, 255=unknown, step=0.2dB
    # 返回一位小数的 dB 值,用整数*10 表示避免浮点
    _sinr_to_db_x10() {
        local v="$1"
        [ -z "$v" ] || [ "$v" = "255" ] && { echo "null"; return; }
        echo "$(( (v - 1) * 2 - 200 ))"
    }
    # RSRQ: 0=-19.5dB, 34=-3dB, 255=unknown, step=0.5dB
    _rsrq_to_db_x10() {
        local v="$1"
        [ -z "$v" ] || [ "$v" = "255" ] && { echo "null"; return; }
        echo "$(( (v - 1) * 5 - 195 ))"
    }
    # RSCP: same as RSSI, 0=-121dBm, 96=-25dBm
    # ECIO: 0=<-32dB, 65=>0dB, step=0.5dB
    _ecio_to_db_x10() {
        local v="$1"
        [ -z "$v" ] || [ "$v" = "255" ] && { echo "null"; return; }
        echo "$(( (v - 1) * 5 - 325 ))"
    }

    # 组装 JSON
    SIM_HCSQ=$(printf '{"sysmode":"%s"' "$sysmode")
    [ -n "$rssi" ] && SIM_HCSQ="${SIM_HCSQ},\"rssi\":${rssi},\"rssi_dbm\":$(_rssi_to_dbm "$rssi")"
    [ -n "$rsrp" ] && SIM_HCSQ="${SIM_HCSQ},\"rsrp\":${rsrp},\"rsrp_dbm\":$(_rsrp_to_dbm "$rsrp")"
    [ -n "$sinr" ] && [ "$sinr" != "255" ] && SIM_HCSQ="${SIM_HCSQ},\"sinr\":${sinr},\"sinr_db\":$(awk "BEGIN {printf \"%.1f\", $(_sinr_to_db_x10 "$sinr")/10}")"
    [ -n "$rsrq" ] && [ "$rsrq" != "255" ] && SIM_HCSQ="${SIM_HCSQ},\"rsrq\":${rsrq},\"rsrq_db\":$(awk "BEGIN {printf \"%.1f\", $(_rsrq_to_db_x10 "$rsrq")/10}")"
    [ -n "$rscp" ] && SIM_HCSQ="${SIM_HCSQ},\"rscp\":${rscp},\"rscp_dbm\":$(_rssi_to_dbm "$rscp")"
    [ -n "$ecio" ] && [ "$ecio" != "255" ] && SIM_HCSQ="${SIM_HCSQ},\"ecio\":${ecio},\"ecio_db\":$(awk "BEGIN {printf \"%.1f\", $(_ecio_to_db_x10 "$ecio")/10}")"

    SIM_HCSQ="${SIM_HCSQ}}"

    _save "hcsq" "${SIM_HCSQ}"

    # 每收到一次有效 HCSQ 采样点立即记录，时间戳按实际到达时间写入
    if [ -n "${ifname}" ] && [ -f /usr/share/oui/rpc/signal-history.py ]; then
        python3 /usr/share/oui/rpc/signal-history.py record "${ifname}" >/dev/null 2>&1 &
    fi

    return 0
}

# 查询E5/stick模式: 1-E5模式, 0-stick模式
# 模组未就绪时可能查不到有效值, 此时休眠2秒后重试, 最多尝试5次; 结果存入E5STICK_MODE
# 返回0表示取到有效值(0/1), 非0表示5次均未取到
function atcmd_get_e5stick
{
    E5STICK_MODE=""

    local tries=0
    while [ ${tries} -lt 10 ]; do
        tries=$(( tries + 1 ))

        E5STICK_MODE=""
        if at_send e5stick_get $1; then
            E5STICK_MODE=$(echo "$_AT_RES" | awk '/^[0-9]+$/{print $1}')
        fi
        # _log "res: $(echo " $_AT_RES " | tr '\n' '|' | cut -c1-200) "   # 已由 _exec_at 统一记录
        _log "current e5stick mode: [${E5STICK_MODE}] (try ${tries}/10)"

        # 取到 0/1 即为有效结果
        case "${E5STICK_MODE}" in
            0|1) return 0 ;;
        esac

        # 休眠3秒后重新查询
        sleep 3
    done

    _log "e5stick mode unknown after ${tries} tries"
    return 1
}

# 设置E5模式: AT^SETE5STICK=1
function atcmd_set_e5
{
    # 先查询当前工作模式, 避免重复设置; 5次均取不到有效值时不设置, 避免误判成需切换而反复复位
    atcmd_get_e5stick $1 || return 0

    [ "x${E5STICK_MODE}" == "x1" ] && return 0

    at_send e5stick_set_on $1 || return 1

    # 模式发生变化, 复位模组使其生效(AT^RESET后模组重启, 不要求返回OK)
    at_send reset $1
    _log "e5stick mode set to 1, AT^RESET sent"

    return 0
}

# 设置stick模式: AT^SETE5STICK=0
function atcmd_set_stick
{
    # 先查询当前工作模式, 避免重复设置; 5次均取不到有效值时不设置, 避免误判成需切换而反复复位
    atcmd_get_e5stick $1 || return 0

    [ "x${E5STICK_MODE}" == "x0" ] && return 0

    at_send e5stick_set_off $1 || return 1

    # 模式发生变化, 复位模组使其生效(AT^RESET后模组重启, 不要求返回OK)
    at_send reset $1
    _log "e5stick mode set to 0, AT^RESET sent"

    return 0
}

# IP地址过滤, E5模式下需要关闭之
function atcmd_init_ipfilterswitch
{
    # 仅E5模式需要关闭IP地址过滤
    local mode=$(uci -q get sim.${ifname}.mode)
    [ "x${mode}" == "xe5" ] || return 0

    # 先查询当前开关状态, 避免重复设置
    at_send ipfilter_get $1 || return 1

    local CUR=$(echo "$_AT_RES" | awk '/\^IPFILTERSWITCH/{gsub(/[^0-9]/,""); if ($0 != "") {print; exit}}')
    [ "x${CUR}" == "x0" ] && return 0

    at_send ipfilter_off $1 || return 1

    return 0
}

# E5模式拨号相关配置
function atcme_init_e5_tdcfg()
{
    local changed=0

    # 1. 先查询拨号配置
    # AT^TDCFG? 返回示例:
    # ^TDCFG:
    # Mode: 2
    # Dmz: not cfg
    # PostRoute: 2
    # LHCM: 192.168.1.1,255.255.255.0,192.168.1.100,192.168.1.200
    # Share-pdp: 0
    # OK
    at_send tdcfg_get $1 || return 1

    local cur_mode=$(echo "$_AT_RES" | awk '/^[[:space:]]*Mode:/{gsub(/[^0-9]/,""); print; exit}')
    local cur_postroute=$(echo "$_AT_RES" | awk '/^[[:space:]]*PostRoute:/{gsub(/[^0-9]/,""); print; exit}')
    local cur_lhcm=$(echo "$_AT_RES" | awk '/^[[:space:]]*LHCM:/{sub(/^[[:space:]]*LHCM:[[:space:]]*/,""); gsub(/[[:space:]]/,""); print; exit}')

    # 期望的DHCP地址池: 按SIM序号分网段, 如sim1->192.168.101.x, sim2->192.168.102.x
    local idx=$(echo "${ifname}" | tr -dc '0-9')
    [ -z "${idx}" ] && idx=1
    local net=$(( 100 + idx ))
    local tgt_lhcm="192.168.${net}.1,255.255.255.0,192.168.${net}.100,192.168.${net}.200"

    # 仅在需要修改配置时停拨并切飞,避免带连接修改后路由或DHCP配置
    if [ "x${cur_mode}" != "x2" ] || [ "x${cur_postroute}" != "x2" ] || [ "x${cur_lhcm}" != "x${tgt_lhcm}" ]; then
        at_send autodial_off "$1"
        atcmd_set_airplane_on "$1"
    fi

    # 2. 设置接口模式(USB E5 + 网口 E5), 仅当不为2时才设置
    if [ "x${cur_mode}" != "x2" ]; then
        at_send tdcfg_mode_e5 $1 || return 1
        changed=1
    fi

    # 3. 设置后路由模式(2-关闭), 仅当不为2时才设置
    if [ "x${cur_postroute}" != "x2" ]; then
        at_send tdcfg_postroute $1 value=2 || return 1
        changed=1
    fi

    # 4. 设置DHCP地址池, 仅当与期望值不一致时才设置
    if [ "x${cur_lhcm}" != "x${tgt_lhcm}" ]; then
        at_send tdcfg_lhcm $1 lhcm="${tgt_lhcm}" || return 1
        changed=1
    fi

    # 5. 配置发生过变化时复位模组使其生效(AT^RESET后模组重启, 不要求返回OK)
    if [ "${changed}" = "1" ]; then
        at_send reset $1
    fi

    return 0
}

# stick模式拨号相关配置
function atcme_init_stick_tdcfg()
{
    # 1. 先查询拨号配置, 避免重复设置
    # AT^TDCFG? 返回示例:
    # ^TDCFG:
    # Mode: 1
    # Dmz: not cfg
    # PostRoute: 2
    # LHCM: 192.168.1.1,255.255.255.0,192.168.1.100,192.168.1.200
    # Share-pdp: 0
    # OK
    at_send tdcfg_get $1 || return 1

    local cur_mode=$(echo "$_AT_RES" | awk '/^[[:space:]]*Mode:/{gsub(/[^0-9]/,""); print; exit}')

    # 2. 设置接口模式(USB Stick + 网口 E5), 仅当不为1时才设置
    [ "x${cur_mode}" == "x1" ] && return 0

    at_send tdcfg_mode_stick $1 || return 1

    return 0
}

# 初始化E5模式
function atcmd_init_e5()
{
    # E5模式: AT^SETE5STICK=1
    atcmd_set_e5 $1

    # IP地址过滤, E5模式下需要关闭之
    atcmd_init_ipfilterswitch "$1"

    # E5模式拨号相关配置
    atcme_init_e5_tdcfg "$1"
}

# 初始化stick模式
function atcmd_init_stick()
{
    # stick模式: AT^SETE5STICK=0
    atcmd_set_stick $1

    # 关闭自动拨号, stick模式由主机侧拨号(AT^NDISDUP)
    # 先查询当前开关状态, 避免重复设置
    at_send autodial_get $1 || return 1

    # 返回: ^SETAUTODIAL:<enable>,... , 第一个字段为开关状态
    local CUR=$(echo "$_AT_RES" | awk -F'[,:]+' '/\^SETAUTODIAL:/{gsub(/[^0-9]/,"",$2); print $2; exit}')
    [ "x${CUR}" == "x0" ] && return 0

    at_send autodial_off $1 || return 1

    # stick模式拨号相关配置
    atcme_init_stick_tdcfg "$1"

    return 0
}

# 设置 stick/E5 模式
function atcmd_init_e5stick
{
    # UCI配置: stick-数据卡模式, e5-路由模式
    local mode=$(uci -q get sim.${ifname}.mode)

    case "${mode}" in
        e5) atcmd_init_e5 $1 ;;       # E5模式
        *)  atcmd_init_stick $1 ;;    # stick模式/未配置, 默认stick
    esac
}

# 关闭CURC自动上报, 避免影响AT指令解析
function atcmd_init_report()
{
    # 直接关闭(不做查询比对): 查询本身也会被URC干扰, 重复设置无副作用
    at_send urc_off $1 || return 1

    return 0
}

# 打开PCIE控制器
function atcmd_init_pcie
{
    at_send pcie_init $1 || return 1

    return 0
}

# 初始化
function atcmd_init
{
    _log "ifname:${ifname} atcmd_init $1"

    # 打开回显
    atcmd_init_echo $1

    # 关闭CURC自动上报, 避免影响AT指令解析
    atcmd_init_report $1

    # 设置 stick/E5 模式
    atcmd_init_e5stick $1

    # 初始化网卡数量为1
    atcmd_init_netnum $1

    # 设置USB端口形态: 固定Linux NCM模式
    atcmd_init_usbmode $1

    # 开启SIM卡热插拔
    atcmd_init_hotplug $1

    # 打开PCIE控制器
    atcmd_init_pcie $1

    return 0
}

# 锁频/锁小区配置应用结果文件路径(供 oui 后端 RPC 立即读取并返回给前端)
function atcmd_lock_apply_file()
{
    echo "/tmp/tracker-sim/${ifname}.lockApply.json"
}

# 写入锁频/锁小区配置应用结果
# 参数: <ok:true|false> <error> <detail> <rat:nr|lte|both> <nr_json> <lte_json>
function atcmd_lock_apply_write()
{
    local ok="$1" error="$2" detail="$3" rat="$4" nr_json="$5" lte_json="$6"
    local file=$(atcmd_lock_apply_file)
    mkdir -p "$(dirname "${file}")" 2>/dev/null
    [ -z "${nr_json}" ] && nr_json="null"
    [ -z "${lte_json}" ] && lte_json="null"
    jq -nc \
        --argjson timestamp "$(date +%s)" \
        --argjson ok "${ok}" \
        --arg error "${error}" \
        --arg detail "${detail}" \
        --arg rat "${rat}" \
        --argjson nr "${nr_json}" \
        --argjson lte "${lte_json}" \
        '{timestamp:$timestamp, ok:$ok, error:$error, detail:$detail, rat:$rat, nr:$nr, lte:$lte}' \
        > "${file}.tmp" 2>/dev/null && mv -f "${file}.tmp" "${file}"
}

function atcmd_lock_apply_fail()
{
    local error="$1" detail="$2" rat="$3"
    atcmd_lock_apply_write "false" "${error}" "${detail}" "${rat}" "null" "null"
}

# 生成与 tracker-sim 回读 AT 后一致的锁状态快照 JSON
function atcmd_lock_snapshot_json()
{
    local op="$1" forbid="$2" bands="$3" arfcn="$4" scs="$5" pci="$6"
    jq -nc \
        --arg op "${op}" \
        --arg forbid "${forbid}" \
        --arg bands "${bands}" \
        --arg arfcn "${arfcn}" \
        --arg scs "${scs}" \
        --arg pci "${pci}" \
        '{operatetype:$op, forbid_flag:$forbid, num:($bands|split(" ")|map(select(length>0))|length|tostring), band:($bands|split(" ")|map(select(length>0))), arfcn:($arfcn|split(" ")|map(select(length>0))), scstype:($scs|split(" ")|map(select(length>0))), pci:($pci|split(" ")|map(select(length>0)))}'
}

function atcmd_nr_band_normalize()
{
    local raw="$1" bands="" b=""
    for b in ${raw//,/ }; do
        b=${b#n}
        b=${b#N}
        [ -z "${b}" ] && continue
        bands="${bands}${bands:+ }${b}"
    done
    printf '%s' "${bands}"
}

function atcmd_lte_band_normalize()
{
    local raw="$1" bands="" b=""
    for b in ${raw//,/ }; do
        b=${b#b}
        b=${b#B}
        b=${b#n}
        b=${b#N}
        [ -z "${b}" ] && continue
        bands="${bands}${bands:+ }${b}"
    done
    printf '%s' "${bands}"
}

# 应用 NR/LTE 锁频与锁小区配置
# 频段锁与 PCI 锁互斥: 设置了锁频段时忽略并解锁所有PCI; 未设置频段锁时才应用自动优选或手动锁小区
function atcmd_apply_lock_config()
{
    local tty="$1"

    if [ -z "${tty}" ] || [ ! -e "${tty}" ]; then
        _log "lock apply: modem not found, tty:${tty}"
        atcmd_lock_apply_fail "模组不存在" "tty not found: ${tty}" "both"
        return 1
    fi

    # 锁频/解锁属于模组级配置, 未插卡或SIM未就绪时也要下发AT指令

    # 频段锁配置
    local nrBandLock=$(uci -q get sim.$ifname.nrBandLock)
    local lteBandLock=$(uci -q get sim.$ifname.lteBandLock)
    local nr_band_active=0 lte_band_active=0 band_lock_active=0
    if [ -n "${nrBandLock}" ] && [ "${nrBandLock}" != "unlocked" ] && [ "${nrBandLock}" != "none" ]; then
        nr_band_active=1
    fi
    if [ -n "${lteBandLock}" ] && [ "${lteBandLock}" != "unlocked" ] && [ "${lteBandLock}" != "none" ]; then
        lte_band_active=1
    fi
    if [ "${nr_band_active}" = "1" ] || [ "${lte_band_active}" = "1" ]; then
        band_lock_active=1
    fi

    # 优选小区: 仅在未设置频段锁时使用探测结果
    AUTO_NR_PCID="" AUTO_NR_BAND="" AUTO_NR_FREQ="" AUTO_NR_SCS=""
    AUTO_LTE_PCID="" AUTO_LTE_BAND="" AUTO_LTE_FREQ=""
    if [ "${band_lock_active}" = "0" ]; then
        atcmd_get_auto_pci_result
    fi

    # 锁5G PCI小区
    local nrPciLockEnable=$(uci -q get sim.$ifname.nrPciLockEnable)
    local nrPciPcid=$(uci -q get sim.$ifname.nrPciPcid)
    local nrPciBand=$(uci -q get sim.$ifname.nrPciBand)
    local nrPciFreq=$(uci -q get sim.$ifname.nrPciFreq)
    local nrPciScs=$(uci -q get sim.$ifname.nrPciScs)
    local nrPciForbidFlag=$(uci -q get sim.$ifname.nrPciForbidFlag)
    [ -z "${nrPciForbidFlag}" ] && nrPciForbidFlag=0

    # 锁LTE PCI小区
    local ltePciLockEnable=$(uci -q get sim.$ifname.ltePciLockEnable)
    local ltePciPcid=$(uci -q get sim.$ifname.ltePciPcid)
    local ltePciBand=$(uci -q get sim.$ifname.ltePciBand)
    local ltePciFreq=$(uci -q get sim.$ifname.ltePciFreq)
    local ltePciForbidFlag=$(uci -q get sim.$ifname.ltePciForbidFlag)
    [ -z "${ltePciForbidFlag}" ] && ltePciForbidFlag=0

    local nr_rc=0 lte_rc=0
    local nr_op="0" nr_fb="0" nr_bands="" nr_arfcn="" nr_scs="" nr_pcid=""
    local lte_op="0" lte_fb="0" lte_bands="" lte_arfcn="" lte_pcid=""

    if [ "${band_lock_active}" = "1" ]; then
        if [ "${nr_band_active}" = "1" ]; then
            nr_op="3"
            nr_bands=$(atcmd_nr_band_normalize "${nrBandLock}")
            atcmd_nr_band_lock "${tty}" "${nrBandLock}"
            nr_rc=$?
        else
            atcmd_nr_unlock "${tty}"
            nr_rc=$?
        fi
    elif [ -n "${AUTO_NR_PCID}" ]; then
        # 优选结果: 锁定自动选出的小区, 禁止切换与重选
        nr_op="2" nr_fb="1" nr_bands="${AUTO_NR_BAND}" nr_arfcn="${AUTO_NR_FREQ}" nr_scs="${AUTO_NR_SCS}" nr_pcid="${AUTO_NR_PCID}"
        atcmd_nr_pci_lock "${tty}" 1 "${AUTO_NR_BAND}" "${AUTO_NR_FREQ}" "${AUTO_NR_SCS}" "${AUTO_NR_PCID}"
        nr_rc=$?
    elif [ -n "${nrPciLockEnable}" ] && [ "${nrPciLockEnable}" = "locked" ]; then
        nr_op="2" nr_fb="${nrPciForbidFlag}" nr_bands="${nrPciBand}" nr_arfcn="${nrPciFreq}" nr_scs="${nrPciScs}" nr_pcid="${nrPciPcid}"
        atcmd_nr_pci_lock "${tty}" "${nrPciForbidFlag}" "${nrPciBand}" "${nrPciFreq}" "${nrPciScs}" "${nrPciPcid}"
        nr_rc=$?
    else
        atcmd_nr_unlock "${tty}"
        nr_rc=$?
    fi

    if [ "${band_lock_active}" = "1" ]; then
        if [ "${lte_band_active}" = "1" ]; then
            lte_op="3"
            lte_bands=$(atcmd_lte_band_normalize "${lteBandLock}")
            atcmd_lte_band_lock "${tty}" "${lteBandLock}"
            lte_rc=$?
        else
            atcmd_lte_unlock "${tty}"
            lte_rc=$?
        fi
    elif [ -n "${AUTO_LTE_PCID}" ]; then
        # 优选结果: 锁定自动选出的小区, 禁止切换与重选
        lte_op="2" lte_fb="1" lte_bands="${AUTO_LTE_BAND}" lte_arfcn="${AUTO_LTE_FREQ}" lte_pcid="${AUTO_LTE_PCID}"
        atcmd_lte_pci_lock "${tty}" 1 "${AUTO_LTE_BAND}" "${AUTO_LTE_FREQ}" "${AUTO_LTE_PCID}"
        lte_rc=$?
    elif [ -n "${ltePciLockEnable}" ] && [ "${ltePciLockEnable}" = "locked" ]; then
        lte_op="2" lte_fb="${ltePciForbidFlag}" lte_bands="${ltePciBand}" lte_arfcn="${ltePciFreq}" lte_pcid="${ltePciPcid}"
        atcmd_lte_pci_lock "${tty}" "${ltePciForbidFlag}" "${ltePciBand}" "${ltePciFreq}" "${ltePciPcid}"
        lte_rc=$?
    else
        atcmd_lte_unlock "${tty}"
        lte_rc=$?
    fi

    if [ "${nr_rc}" != "0" ] || [ "${lte_rc}" != "0" ]; then
        local fail_rat="both"
        [ "${nr_rc}" != "0" ] && [ "${lte_rc}" = "0" ] && fail_rat="nr"
        [ "${nr_rc}" = "0" ] && [ "${lte_rc}" != "0" ] && fail_rat="lte"
        _log "lock apply failed: nr_rc=${nr_rc} lte_rc=${lte_rc} rat=${fail_rat}"
        atcmd_lock_apply_fail "AT指令执行失败" "nr_rc=${nr_rc} lte_rc=${lte_rc}" "${fail_rat}"
        return 1
    fi

    # 成功: 立即更新运行时锁状态文件, 前端状态卡片无需等待下一轮AT查询
    local nr_snapshot=$(atcmd_lock_snapshot_json "${nr_op}" "${nr_fb}" "${nr_bands}" "${nr_arfcn}" "${nr_scs}" "${nr_pcid}")
    local lte_snapshot=$(atcmd_lock_snapshot_json "${lte_op}" "${lte_fb}" "${lte_bands}" "${lte_arfcn}" "" "${lte_pcid}")
    [ -n "${nr_snapshot}" ] && _save "nrlock_setting" "${nr_snapshot}"
    [ -n "${lte_snapshot}" ] && _save "ltelock_setting" "${lte_snapshot}"
    atcmd_lock_apply_write "true" "" "" "both" "${nr_snapshot}" "${lte_snapshot}"
    _log "lock apply ok: ${nr_snapshot} | ${lte_snapshot}"
    return 0
}

# 拨号
function dial
{
    # 必须先断开连接才能激活PDP上下文
    atcmd_disconnect $1

    # 设置APN
    local apn=$(uci -q get sim.$ifname.apn)
    [ -z ${apn} ] && {
        echo "apn required! (uci -q get sim.$ifname.apn)"
        # logger -t "NCM" "ifname:${ifname} apn required! (uci -q get sim.$ifname.apn)"
        return 1
    }
    atcmd_set_apn $1 $apn

    # 设置入网方式
    local net=$(uci -q get sim.$ifname.net)
    atcmd_set_net $1 $net

    # 设置鉴权
    local auth=$(uci -q get sim.$ifname.auth)
    local user=$(uci -q get sim.$ifname.user)
    local passwd=$(uci -q get sim.$ifname.passwd)
    atcmd_set_auth $1 $auth $user $passwd

    # 应用 NR/LTE 锁频与锁小区配置(自动优选结果优先)
    atcmd_apply_lock_config "$1"

    # 切换一次飞行模式
    atcmd_set_airplane_on $1
    sleep 3
    atcmd_set_airplane_off $1

    # 拨号
    if atcmd_stick_connect $1; then
        return 0
    fi

    return 1
}

# E5模式设置自动拨号
function atcmd_e5_autodial()
{
    # 模组软重启后会重新枚举, 调用方传入的 ttyUSB 可能已失效; 先按 UCI 的 usb/ttyUSB 重新解析
    local sysfs=$(uci -q get sim.${ifname}.usb)
    local tty_if=$(uci -q get sim.${ifname}.ttyUSB)
    local tty="$1"
    local node=""
    if [ -n "${sysfs}" ] && [ -n "${tty_if}" ] && [ -d "${sysfs}/${tty_if}" ]; then
        node=$(ls "${sysfs}/${tty_if}" 2>/dev/null | grep ttyUSB | head -n 1)
        [ -n "${node}" ] && tty="/dev/${node}"
    fi

    # UCI配置: APN/用户名/密码/鉴权
    local apn=$(uci -q get sim.${ifname}.apn)
    local user=$(uci -q get sim.${ifname}.user)
    local passwd=$(uci -q get sim.${ifname}.passwd)

    # 鉴权类型: 0-不使用握手协议, 1-PAP, 2-CHAP
    local auth=$(echo "$(uci -q get sim.${ifname}.auth)" | tr 'a-z' 'A-Z')
    local auth_type=0
    [ "PAP" == "${auth}" ] && auth_type=1
    [ "CHAP" == "${auth}" ] && auth_type=2

    # 1. 查询自动拨号状态: 已开启且参数一致时不再关闭/重设, 避免每次拨号把模组打回冷启动
    at_send autodial_get "${tty}" || {
        _log "ifname:${ifname} query autodial failed, skip this round"
        return 1
    }
    local ad_enable=$(echo "${_AT_RES}" | sed -n 's/.*\^SETAUTODIA[L]*: *\([01]\).*/\1/p' | head -n 1)
    local ad_params=$(echo "${_AT_RES}" | tr -d '\r' | sed -n 's/.*\^SETAUTODIA[L]*:\([^ ]*\).*/\1/p' | head -n 1 | tr -d '"' | awk -F',' '{if (NF >= 7) {gsub(/[^0-9]/, "", $7); print $4"|"$5"|"$6"|"$7}}')

    local cfg_now="${apn}|${user}|${passwd}|${auth_type}"
    local cfg_mark="/tmp/tracker-sim/sim/${ifname}/e5_dial_cfg"
    local cfg_reset_mark="/tmp/tracker-sim/sim/${ifname}/e5_cfg_reset"
    mkdir -p "$(dirname "${cfg_mark}")" 2>/dev/null
    local cfg_saved=""
    [ -f "${cfg_mark}" ] && cfg_saved=$(cat "${cfg_mark}" 2>/dev/null)
    local cfg_reset_saved=""
    [ -f "${cfg_reset_mark}" ] && cfg_reset_saved=$(cat "${cfg_reset_mark}" 2>/dev/null)

    local need_cfg=1 cfg_ok=0
    if [ "${ad_enable}" = "1" ]; then
        if [ -n "${ad_params}" ]; then
            if [ "${ad_params}" = "${cfg_now}" ]; then
                need_cfg=0
                cfg_ok=1
            fi
        elif [ -n "${cfg_saved}" ]; then
            if [ "${cfg_saved}" = "${cfg_now}" ]; then
                need_cfg=0
                cfg_ok=1
            fi
        else
            # 模组只返回使能位, 参数无法比较; 按已配置处理, 避免每次开机都复位
            need_cfg=0
            cfg_ok=1
        fi
    fi

    # 已经为这份配置复位过一次仍然读不回一致结果时, 不再重设, 避免反复重启模组
    if [ "${need_cfg}" = "1" ] && [ "${cfg_reset_saved}" = "${cfg_now}" ]; then
        _log "ifname:${ifname} autodial config still differs after reset, skip reconfig"
        need_cfg=0
    fi
    [ "${cfg_ok}" = "1" ] && rm -f "${cfg_reset_mark}"

    if [ "${need_cfg}" = "1" ]; then
        _log "ifname:${ifname} update autodial config"
        if [ "${ad_enable}" = "1" ]; then
            at_send autodial_off "${tty}" || return 1
            sleep 3
        fi

        local auth_name="无"
        [ "${auth_type}" = "1" ] && auth_name="PAP"
        [ "${auth_type}" = "2" ] && auth_name="CHAP"
        local apn_disp="${apn:-空}"
        if ! at_send autodial_on "${tty}" apn="${apn}" user="${user}" passwd="${passwd}" \
                auth_type="${auth_type}" apn_disp="${apn_disp}" auth_name="${auth_name}"; then
            # 网络注册 URC 可能把 OK 顶掉, 用查询命令确认是否已经打开
            local retry=0 ok=0
            while [ ${retry} -lt 3 ]; do
                retry=$((retry + 1))
                sleep 3
                if at_send autodial_get "${tty}" && \
                   echo "${_AT_RES}" | grep -q '\^SETAUTODIA[L]*:1'; then
                    ok=1
                    break
                fi
            done
            if [ "${ok}" != "1" ]; then
                echo "${cfg_now}" > "${cfg_reset_mark}"
                _log "ifname:${ifname} enable autodial failed, reset modem"
                at_send reset "${tty}"
                return 1
            fi
            _log "ifname:${ifname} autodial enabled (verified)"
        fi
        echo "${cfg_now}" > "${cfg_mark}"
    fi

    # 2. 入网方式变化时按手册处理: C5GOPTION 设置前先切飞行模式, 设置完软重启才生效
    local net=$(uci -q get sim.${ifname}.net)
    [ -z "${net}" ] && net="auto"
    local want_net=$(echo "${net}" | tr 'a-z' 'A-Z')

    # 不能直接用 atcmd_get_net 判断: 它解析 SYSCFGEX 的 LTE 分支时变量里带了
    # "acqorder=" 前缀, "03" 永远匹配不上, 会把 LTE 误判成 AUTO/SA/NSA, 造成反复复位
    # 另外响应里会带回显的 "AT^SYSCFGEX?" 行, 必须按 "^SYSCFGEX:" 取值, 不能用字段位置
    at_send syscfgex_get "${tty}" || return 1
    local acqorder=$(echo "${_AT_RES}" | tr -d '"' | sed -n 's/.*\^SYSCFGEX: *\([0-9A-Fa-f]*\).*/\1/p' | head -n 1)
    local cur_net=""
    case "${acqorder}" in
        03) cur_net="LTE" ;;
        *)
            at_send c5goption_get "${tty}" || return 1
            local c5g=$(echo "${_AT_RES}" | tr -d '"' | sed -n 's/.*\^C5GOPTION: *\([0-9]\), *\([0-9]\), *\([0-9]\).*/\1,\2,\3/p' | head -n 1)
            case "${c5g}" in
                1,1,1) cur_net="AUTO" ;;
                1,0,1) cur_net="SA" ;;
                0,1,0) cur_net="NSA" ;;
            esac
            ;;
    esac

    # 同一个入网方式只主动复位一次, 避免模组重启后配置未生效时无限重启
    local reset_mark="/tmp/tracker-sim/sim/${ifname}/net_reset"
    mkdir -p "$(dirname "${reset_mark}")" 2>/dev/null

    if [ "${cur_net}" = "${want_net}" ]; then
        rm -f "${reset_mark}"
    else
        _log "ifname:${ifname} net change: ${cur_net:-unknown} -> ${want_net}"

        atcmd_set_airplane_on "${tty}" || return 1
        if ! atcmd_set_net "${tty}" "${net}"; then
            _log "ifname:${ifname} set net failed"
            atcmd_set_airplane_off "${tty}"
            return 1
        fi

        case "${want_net}" in
            AUTO|SA|NSA)
                local last_reset=""
                [ -f "${reset_mark}" ] && last_reset=$(cat "${reset_mark}" 2>/dev/null)
                if [ "${last_reset}" = "${want_net}" ]; then
                    # 上次已经为这个入网方式复位过, 再复位只会让模组无限重启
                    _log "ifname:${ifname} net still ${cur_net:-unknown} after reset, skip reset"
                    atcmd_set_airplane_off "${tty}"
                else
                    echo "${want_net}" > "${reset_mark}"
                    _log "ifname:${ifname} reset modem to apply 5g option, wait for ncm.sh redial"
                    at_send reset "${tty}"      # 模组重启, 正常情况下不返回 OK

                    # 模组重启后会由 ncm.sh 重新走初始化/拨号流程, 这里直接返回失败, 不阻塞等待
                    return 1
                fi
                ;;
            *)
                atcmd_set_airplane_off "${tty}" || return 1
                ;;
        esac
    fi

    # 3. 自动拨号参数刚变化时, 按手册软重启一次后交给 ncm.sh 重拨
    if [ "${need_cfg}" = "1" ]; then
        echo "${cfg_now}" > "${cfg_reset_mark}"
        _log "ifname:${ifname} reset modem to apply autodial config, wait for ncm.sh redial"
        at_send reset "${tty}"
        return 1
    fi

    # 4. 应用 NR/LTE 锁频与锁小区配置(自动优选结果优先)
    if ! atcmd_apply_lock_config "${tty}"; then
        _log "ifname:${ifname} apply lock config failed"
    fi

    # 5. 切换一次飞行模式, 使锁频/锁小区配置生效
    atcmd_set_airplane_on "${tty}"
    sleep 3
    atcmd_set_airplane_off "${tty}"

    # 7. 等待 PDP 激活(E5 自动拨号激活的 CID 不固定, 任意上下文激活即可)
    atcmd_wait_pdp_active any "${tty}" || return 1

    return 0
}

# 拨号
function atcmd_dial
{
    # E5模式由模组自动拨号: 配置自动拨号参数后交由模组拨号, 主机侧无需检查地址/重新拨号
    local mode=$(uci -q get sim.${ifname}.mode)
    if [ "x${mode}" == "xe5" ]; then
        atcmd_e5_autodial $1 || return 1
        return 0
    fi

    # 检查是否插卡
    if ! atcmd_get_sim_status_realtime $1; then
        # SIM状态查询失败时也应用锁频/解锁配置, 保证模组锁状态与配置同步
        atcmd_apply_lock_config "$1"
        _log "ifname:${ifname} query sim status failed"
        return 1
    fi

    # 判断SIM_STATUS中是否包含: "SIM Initialized" 或 "SIM Ready"
    if ! echo "${SIM_STATUS}" | grep -qE "SIM Initialized|SIM Ready"; then
        # 未插卡/未就绪时仍执行锁频/解锁AT指令, 仅跳过拨号
        atcmd_apply_lock_config "$1"
        _log "ifname:${ifname} sim not ready: ${SIM_STATUS}"
        return 1
    fi

    # 获取iccid
    atcmd_get_iccid $1

    # 获取imsi
    atcmd_get_imsi $1

    # 检查是否需要重新拨号
    atcmd_get_addr $1
    # IPv4
    [ -z "${SIM_IPv4}" ] || { 
        echo "IPv4: ${SIM_IPv4}"
        # logger -t "NCM" "ifname:${ifname} IPv4:${SIM_IPv4}"
    } 
    [ -z "${SIM_IPv4}" ] && { 
        echo "IPv4 not ready!"
        # logger -t "NCM" "ifname:${ifname} IPv4 not ready!"
    }
    # IPv6
    [ -z "${SIM_IPv6}" ] || {
        echo "IPv6: ${SIM_IPv6}"
        # logger -t "NCM" "ifname:${ifname} IPv6: ${SIM_IPv6}"
    }
    [ -z "${SIM_IPv6}" ] && {
        echo "IPv6 not ready!"
        # logger -t "NCM" "ifname:${ifname} IPv6 not ready!"
    }

    # 拨号
    if ! dial $1; then
        return 1
    fi

    return 0
}

# 加载AT指令目录到内存(进程内仅解析一次)
_at_catalog_load || :

# 每 15 秒后台执行一次短信归档：保存到 /opt/sim/<ifname>，满 50 条后清理最旧记录，并清空 SIM 卡短信存储
if [ -n "$ifname" ] && [ -n "$ttyUSB" ] && [ -f /usr/share/oui/rpc/sms-sync.py ]; then
    _sms_last_sync=$(cat "/tmp/tracker-sim/${ifname}/sms_sync_ts" 2>/dev/null || echo 0)
    _sms_now=$(date +%s)
    if [ $((_sms_now - _sms_last_sync)) -ge 15 ]; then
        echo "$_sms_now" > "/tmp/tracker-sim/${ifname}/sms_sync_ts"
        flock -n "/tmp/oui-sms-worker-${ifname}.lock" python3 /usr/share/oui/rpc/sms-sync.py "$ifname" "$ttyUSB" >/dev/null 2>&1 &
    fi
fi
