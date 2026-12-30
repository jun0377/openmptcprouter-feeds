#!/bin/sh
# 生成 tcp-probe 客户端配置，并建立每条链路到服务端的专用策略路由。
#
# 用法: gen-config.sh [conf输出路径] [--cleanup]
#
# 策略路由约定（与客户端守护进程一致）：
#   mark  = 37120 + idx  (0x9100 + idx)
#   table = 6200 + idx
#   prio  = 15 + idx     (高于 OMR 的 45/50/100 规则)
#
# 探测流量由客户端 socket 设置 SO_MARK/SO_BINDTODEVICE/bind(源IP) 后，
# 命中 fwmark 规则走对应链路的路由表，绕开 VPN/代理与主表默认路由。

. /lib/functions.sh

CONF_OUT="${1:-/var/etc/tcp-probe.conf}"
MODE="${2:-}"
MAX_LINKS=16
BASE_TABLE=6200
BASE_PRIO=15
BASE_MARK=37120 # 0x9100

cleanup_policy() {
	local i=0

	while [ "$i" -lt "$MAX_LINKS" ]; do
		while ip -4 rule del priority $((BASE_PRIO + i)) 2>/dev/null; do :; done
		ip -4 route flush table $((BASE_TABLE + i)) 2>/dev/null
		i=$((i + 1))
	done
}

if [ "$MODE" = "--cleanup" ]; then
	cleanup_policy
	rm -f "$CONF_OUT"
	exit 0
fi

cfg_get() {
	local v

	v=$(uci -q get "tcp-probe.config.$1" 2>/dev/null)
	[ -z "$v" ] && v="$2"
	printf '%s' "$v"
}

ENABLE=$(cfg_get enable 1)
if [ "$ENABLE" = "0" ]; then
	cleanup_policy
	rm -f "$CONF_OUT"
	exit 0
fi

PORT=$(cfg_get port 65501)
SN=$(cfg_get sn "")
[ -z "$SN" ] && SN=$(uci -q get openmptcprouter.settings.serial 2>/dev/null)
[ -z "$SN" ] && SN=$(cat /proc/sys/kernel/hostname 2>/dev/null)
[ -z "$SN" ] && SN="unknown"
SN=$(printf '%s' "$SN" | tr -c 'A-Za-z0-9_.-' '_' | cut -c1-32)

HEARTBEAT_MS=$(cfg_get heartbeat_ms 1000)
REPLY_TIMEOUT_MS=$(cfg_get reply_timeout_ms 1000)
CONNECT_TIMEOUT_MS=$(cfg_get connect_timeout_ms 1500)
FAILURE_TRIES=$(cfg_get failure_tries 3)
RECOVERY_TRIES=$(cfg_get recovery_tries 3)
FAILURE_LATENCY_MS=$(cfg_get failure_latency_ms 1000)
RECOVERY_LATENCY_MS=$(cfg_get recovery_latency_ms 500)
FAILURE_LOSS_PCT=$(cfg_get failure_loss_pct 40)
RECOVERY_LOSS_PCT=$(cfg_get recovery_loss_pct 10)
STATUS_FILE=$(cfg_get status_file /var/run/tcp-probe/status.jsonl)
DB_DIR=$(cfg_get db_dir /opt/db/tcp-probe)
SAMPLE_INTERVAL_MS=$(cfg_get sample_interval_ms 1000)
SAMPLE_MAX=$(cfg_get sample_max 3600)

SERVERS=""
add_server() {
	local ip="$1" resolved

	[ -z "$ip" ] && return
	case "$ip" in
		*[!0-9.]*)
			resolved=$(resolveip -4 -t 3 "$ip" 2>/dev/null | head -n 1)
			[ -z "$resolved" ] && return
			ip="$resolved"
			;;
	esac
	echo "$ip" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || return
	case " $SERVERS " in
		*" $ip "*) return ;;
	esac
	SERVERS="$SERVERS $ip"
}

# 优先使用 tcp-probe 显式配置的 servers
# 包名含 '-'，config_load 生成的变量名在 ash 中不合法，这里直接用 uci get 读取 list
UCI_SERVERS=$(uci -q get tcp-probe.config.servers 2>/dev/null)
UCI_IFACES=$(uci -q get tcp-probe.config.interfaces 2>/dev/null)
for s in $UCI_SERVERS; do
	add_server "$s"
done

# 未显式配置时读取 openmptcprouter 的 server 配置
if [ -z "$SERVERS" ]; then
	collect_server_ip() {
		add_server "$1"
	}
	collect_server() {
		local s="$1" disabled

		config_get disabled "$s" disabled 0
		[ "$disabled" = "1" ] && return
		config_list_foreach "$s" ip collect_server_ip
	}
	config_load openmptcprouter
	config_foreach collect_server server
fi

if [ -z "$SERVERS" ]; then
	echo "[tcp-probe] no server found" >&2
	exit 1
fi

LINK_LINES=""
LINK_IDX=0

try_link() {
	local iface="$1" st up dev ip4 gw mark

	case "$iface" in
		''|loopback|lan*|if0*|EasyTier|omrvpn|glorytun|omr6in4|omr_single*|wan6)
			return
			;;
	esac
	case "$iface" in
		*[!A-Za-z0-9_]*) return ;;
	esac
	[ "$LINK_IDX" -ge "$MAX_LINKS" ] && return

	st=$(ubus call "network.interface.$iface" status 2>/dev/null)
	[ -z "$st" ] && return
	up=$(printf '%s' "$st" | jsonfilter -e '@.up' 2>/dev/null)
	[ "$up" = "true" ] || return

	dev=$(printf '%s' "$st" | jsonfilter -e '@.l3_device' 2>/dev/null)
	[ -z "$dev" ] && dev=$(printf '%s' "$st" | jsonfilter -e '@.device' 2>/dev/null)
	[ -z "$dev" ] && dev=$(uci -q get "network.$iface.device" 2>/dev/null)
	[ -z "$dev" ] && dev=$(uci -q get "network.$iface.ifname" 2>/dev/null)
	case "$dev" in
		*@*) dev=$(printf '%s' "$st" | jsonfilter -e '@.device' 2>/dev/null) ;;
	esac
	[ -z "$dev" ] && return

	ip4=$(printf '%s' "$st" | jsonfilter -e '@["ipv4-address"][0].address' 2>/dev/null)
	[ -z "$ip4" ] && ip4=$(uci -q get "network.$iface.ipaddr" 2>/dev/null | cut -d/ -f1)
	[ -z "$ip4" ] && return

	gw=$(printf '%s' "$st" | jsonfilter -q -l 1 -e '@.route[@.target="0.0.0.0"].nexthop' 2>/dev/null)
	# NCM/3G 等接口的默认路由可能挂在 inactive.route（如 sim5），需兜底读取
	[ -z "$gw" ] && gw=$(printf '%s' "$st" | jsonfilter -q -l 1 -e '@.inactive.route[@.target="0.0.0.0"].nexthop' 2>/dev/null)
	[ -z "$gw" ] && gw=$(uci -q get "network.$iface.gateway" 2>/dev/null)
	[ -z "$gw" ] && gw=$(ip -4 route show default dev "$dev" 2>/dev/null | awk '$1 == "default" && $2 == "via" {print $3; exit}')
	if [ -z "$gw" ]; then
		local gw_table
		gw_table=$(uci -q get "network.$iface.ip4table" 2>/dev/null)
		[ -n "$gw_table" ] && gw=$(ip -4 route show default table "$gw_table" 2>/dev/null | awk '$1 == "default" && $2 == "via" {print $3; exit}')
	fi
	[ "$gw" = "0.0.0.0" ] && gw=""
	[ -z "$gw" ] && gw="-"

	mark=$((BASE_MARK + LINK_IDX))
	LINK_LINES="${LINK_LINES}link=${iface};${dev};${ip4};${gw};${mark}
"
	LINK_IDX=$((LINK_IDX + 1))
}

if [ -n "$UCI_IFACES" ]; then
	for iface in $UCI_IFACES; do
		try_link "$iface"
	done
else
	for iface in $(uci -q show network 2>/dev/null | sed -n 's/^network\.\([A-Za-z0-9_]*\)=interface$/\1/p'); do
		try_link "$iface"
	done
fi

# 聚合隧道也使用相同方式探测：走 VPN overlay 设备（如 selfvpn 的 stun）
try_tunnel_link() {
	local st up dev ip4 mark

	[ "$(uci -q get openmptcprouter.settings.vpn 2>/dev/null)" = "none" ] && return
	[ "$LINK_IDX" -ge "$MAX_LINKS" ] && return
	st=$(ubus call network.interface.omrvpn status 2>/dev/null)
	[ -z "$st" ] && return
	up=$(printf '%s' "$st" | jsonfilter -e '@.up' 2>/dev/null)
	[ "$up" = "true" ] || return
	dev=$(printf '%s' "$st" | jsonfilter -e '@.l3_device' 2>/dev/null)
	[ -z "$dev" ] && dev=$(printf '%s' "$st" | jsonfilter -e '@.device' 2>/dev/null)
	[ -z "$dev" ] && return
	ip4=$(ip -4 -o addr show dev "$dev" 2>/dev/null | awk '{print $4; exit}' | cut -d/ -f1)
	[ -z "$ip4" ] && return

	mark=$((BASE_MARK + LINK_IDX))
	LINK_LINES="${LINK_LINES}link=omrvpn;${dev};${ip4};-;${mark}
"
	LINK_IDX=$((LINK_IDX + 1))
}

try_tunnel_link

if [ -z "$LINK_LINES" ]; then
	echo "[tcp-probe] no underlay link found" >&2
	cleanup_policy
	exit 1
fi

# 重建策略路由：先清理旧规则/路由表，再按链路写入
cleanup_policy
idx=0
printf '%s' "$LINK_LINES" | while IFS= read -r entry; do
	[ -z "$entry" ] && continue
	fields=${entry#link=}
	iface=${fields%%;*}
	rest=${fields#*;}
	dev=${rest%%;*}
	rest=${rest#*;}
	ip4=${rest%%;*}
	rest=${rest#*;}
	gw=${rest%%;*}
	mark=${rest#*;}

	table=$((BASE_TABLE + idx))
	prio=$((BASE_PRIO + idx))
	ip -4 route flush table "$table" 2>/dev/null
	for srv in $SERVERS; do
		if [ "$gw" != "-" ] && [ -n "$gw" ]; then
			ip -4 route replace "$srv/32" via "$gw" dev "$dev" src "$ip4" table "$table" 2>/dev/null ||
				logger -t "tcp-probe" "add route $srv via $gw dev $dev table $table failed"
		else
			ip -4 route replace "$srv/32" dev "$dev" src "$ip4" table "$table" 2>/dev/null ||
				logger -t "tcp-probe" "add route $srv dev $dev table $table failed"
		fi
	done
	ip -4 rule add priority "$prio" fwmark "$mark" lookup "$table" 2>/dev/null ||
		logger -t "tcp-probe" "add rule priority $prio fwmark $mark table $table failed"
	idx=$((idx + 1))
done

# 写出客户端配置（原子替换）
mkdir -p "$(dirname "$CONF_OUT")"
[ -n "$STATUS_FILE" ] && mkdir -p "$(dirname "$STATUS_FILE")"
[ -n "$DB_DIR" ] && mkdir -p "$DB_DIR"
tmp="${CONF_OUT}.tmp.$$"
{
	echo "# generated by tcp-probe gen-config.sh"
	echo "port=$PORT"
	echo "sn=$SN"
	echo "heartbeat_ms=$HEARTBEAT_MS"
	echo "reply_timeout_ms=$REPLY_TIMEOUT_MS"
	echo "connect_timeout_ms=$CONNECT_TIMEOUT_MS"
	echo "failure_tries=$FAILURE_TRIES"
	echo "recovery_tries=$RECOVERY_TRIES"
	echo "failure_latency_ms=$FAILURE_LATENCY_MS"
	echo "recovery_latency_ms=$RECOVERY_LATENCY_MS"
	echo "failure_loss_pct=$FAILURE_LOSS_PCT"
	echo "recovery_loss_pct=$RECOVERY_LOSS_PCT"
	echo "status_file=$STATUS_FILE"
	echo "db_dir=$DB_DIR"
	echo "sample_interval_ms=$SAMPLE_INTERVAL_MS"
	echo "sample_max=$SAMPLE_MAX"
	for s in $SERVERS; do
		echo "server=$s"
	done
	printf '%s' "$LINK_LINES"
} > "$tmp" || {
	rm -f "$tmp"
	exit 1
}
mv -f "$tmp" "$CONF_OUT"
exit 0
