#!/bin/sh
# 生成 tcp-probe 默认 UCI 配置中的被测接口列表。
#
# 从 /etc/config/network 中提取 simx / SIMx / Simx / WANx / Wanx / wanx
# 格式命名的接口（x 为数字后缀），写入 /etc/config/tcp-probe 的 interfaces 列表；
# 聚合隧道 omrvpn 由 gen-config.sh 单独探测，不在此列表内。

TCP_PROBE_CFG=/etc/config/tcp-probe

if [ ! -f "$TCP_PROBE_CFG" ]; then
	mkdir -p /etc/config
	printf "config tcp-probe 'config'\n\toption enable '0'\n" > "$TCP_PROBE_CFG"
fi

# 从/etc/config/network 中提取simx 、SIMx 、Simx 、WANx 、Wanx 、wanx 格式命名的接口
IFACES=$(uci -q show network 2>/dev/null \
	| sed -n 's/^network\.\([A-Za-z0-9_]*\)=interface$/\1/p' \
	| grep -E '^(sim|SIM|Sim|wan|WAN|Wan)[0-9]+$' \
	| awk '!seen[$0]++')

uci -q delete tcp-probe.config.interfaces 2>/dev/null
for iface in $IFACES; do
	uci -q add_list "tcp-probe.config.interfaces=$iface"
done
uci -q commit tcp-probe 2>/dev/null
exit 0
