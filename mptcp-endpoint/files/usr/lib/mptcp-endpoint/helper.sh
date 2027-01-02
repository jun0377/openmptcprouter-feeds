#!/bin/sh
# mptcp-endpoint 接管条件检查（供 mptcp init / hotplug / omr-schedule 共用）
# 仅当处于聚合模式、传输模式为 TCP(selfvpn) 且“排除差链路”开关开启时接管 endpoint

mptcp_endpoint_takeover_active() {
	[ "$(uci -q get global.global.mode 2>/dev/null)" = "aggregate" ] || return 1
	[ "$(uci -q get mptcp-endpoint.settings.enabled 2>/dev/null)" = "1" ] || return 1

	local vpn
	vpn="$(uci -q get openmptcprouter.settings.vpn 2>/dev/null)"
	[ -z "$vpn" ] && vpn="selfvpn"
	[ "$vpn" = "selfvpn" ] || return 1

	[ -x /usr/sbin/mptcp-endpoint ] || return 1
	# daemon 未运行时回退给 mptcp init，避免开关开着但无人管理 endpoint
	pidof mptcp-endpoint >/dev/null 2>&1 || return 1
	return 0
}
