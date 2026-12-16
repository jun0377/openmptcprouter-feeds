#!/bin/sh
# EasyTier Firewall Management
# Manages firewall rules and network interfaces for EasyTier

. /usr/share/easytier/log.sh 2>/dev/null || true
# 管理防火墙 forwarding 规则：仅当规则不存在或字段与期望不一致时才写入
# 参数: section 规则名, src 源区域, dest 目标区域, enabled 1=启用 0=删除, desc 变更日志描述
manage_forwarding() {
	local section="$1"
	local src="$2"
	local dest="$3"
	local enabled="$4"
	local desc="$5"
	local changed=0

	if [ "$enabled" = "1" ]; then
		[ "$(uci -q get firewall.$section)" = "forwarding" ] || { uci -q delete "firewall.$section"; uci set "firewall.$section=forwarding"; changed=1; }
		[ "$(uci -q get firewall.$section.src)" = "$src" ] || { uci set "firewall.$section.src=$src"; changed=1; }
		[ "$(uci -q get firewall.$section.dest)" = "$dest" ] || { uci set "firewall.$section.dest=$dest"; changed=1; }
		[ "$changed" = "1" ] && easytier_log "$desc"
	else
		[ -z "$(uci -q get firewall.$section)" ] || uci -q delete "firewall.$section"
	fi
}

# 管理防火墙 rule：仅当规则不存在或字段与期望不一致时才写入/删除
# 参数: section 规则名, target 目标动作, src 源区域, proto 协议, dest_port 端口, enabled 1=启用 0=删除, desc 变更日志描述
manage_firewall_rule() {
	local section="$1"
	local target="$2"
	local src="$3"
	local proto="$4"
	local dest_port="$5"
	local enabled="$6"
	local desc="$7"
	local changed=0

	if [ "$enabled" = "1" ]; then
		[ "$(uci -q get firewall.$section)" = "rule" ] || { uci -q delete "firewall.$section"; uci set "firewall.$section=rule"; changed=1; }
		[ "$(uci -q get firewall.$section.name)" = "$section" ] || { uci set "firewall.$section.name=$section"; changed=1; }
		[ "$(uci -q get firewall.$section.target)" = "$target" ] || { uci set "firewall.$section.target=$target"; changed=1; }
		[ "$(uci -q get firewall.$section.src)" = "$src" ] || { uci set "firewall.$section.src=$src"; changed=1; }
		[ "$(uci -q get firewall.$section.proto)" = "$proto" ] || { uci set "firewall.$section.proto=$proto"; changed=1; }
		[ "$(uci -q get firewall.$section.dest_port)" = "$dest_port" ] || { uci set "firewall.$section.dest_port=$dest_port"; changed=1; }
		[ "$(uci -q get firewall.$section.enabled)" = "1" ] || { uci set "firewall.$section.enabled=1"; changed=1; }
		[ "$changed" = "1" ] && easytier_log "$desc"
	else
		[ -z "$(uci -q get "firewall.$section")" ] || uci -q delete "firewall.$section"
	fi
}

# 配置防火墙端口放行规则、EasyTier 网络接口及区域转发关系
set_firewall() {

		# Check if auto_config_firewall is enabled
		if [ "$auto_config_firewall" != "1" ]; then
			easytier_log "自动防火墙配置已禁用，跳过配置"
			return
		fi
		
# 端口防火墙规则（仅当端口配置变化时写入/更新，未配置时删除旧规则）
		[ -n "$tcp_port" ] && _fw_rule_en=1 || _fw_rule_en=0
		manage_firewall_rule "easytier_tcp_udp" "ACCEPT" "wan" "tcp udp" "$tcp_port" "$_fw_rule_en" "添加防火墙规则 easytier_tcp_udp 放行端口 ${tcp_port} "
		[ -n "$wss_port" ] && _fw_rule_en=1 || _fw_rule_en=0
		manage_firewall_rule "easytier_wss" "ACCEPT" "wan" "tcp" "$wss_port" "$_fw_rule_en" "添加防火墙规则 easytier_wss 放行端口 ${wss_port} "
		[ -n "$ws_port" ] && _fw_rule_en=1 || _fw_rule_en=0
		manage_firewall_rule "easytier_ws" "ACCEPT" "wan" "tcp" "$ws_port" "$_fw_rule_en" "添加防火墙规则 easytier_ws 放行端口 ${ws_port} "
		[ -n "$wg_port" ] && _fw_rule_en=1 || _fw_rule_en=0
		manage_firewall_rule "easytier_wg" "ACCEPT" "wan" "udp" "$wg_port" "$_fw_rule_en" "添加防火墙规则 easytier_wg 放行端口 ${wg_port} "
		[ -n "$quic_port" ] && _fw_rule_en=1 || _fw_rule_en=0
		manage_firewall_rule "easytier_quic" "ACCEPT" "wan" "tcp udp" "$quic_port" "$_fw_rule_en" "添加防火墙规则 easytier_quic 放行端口 ${quic_port} "
		
		[ -z "$tunname" ] && tunname="easytier-tun"
		
		# 自动在/etc/config/network配置里创建 EasyTier 虚拟网卡对应的接口
		if [ "$auto_config_interface" = "1" ]; then
			easytier_log "自动网络接口配置已启用"
			iface_changed=0
			[ "$(uci -q get network.EasyTier)" = "interface" ] || { uci -q delete network.EasyTier >/dev/null 2>&1; uci set network.EasyTier='interface'; iface_changed=1; }
			if [ -z "$ipaddr" ]; then
				iface_proto='none'
			else
				iface_proto='static'
			fi
			[ "$(uci -q get network.EasyTier.proto)" = "$iface_proto" ] || { uci set network.EasyTier.proto="$iface_proto"; iface_changed=1; }
			if [ "$iface_proto" = "static" ]; then
				[ "$(uci -q get network.EasyTier.ipaddr)" = "$ipaddr" ] || { uci set network.EasyTier.ipaddr="$ipaddr"; iface_changed=1; }
				[ -z "$interface_netmask" ] && interface_netmask="255.0.0.0"
				[ "$(uci -q get network.EasyTier.netmask)" = "$interface_netmask" ] || { uci set network.EasyTier.netmask="$interface_netmask"; iface_changed=1; }
			else
				[ -z "$(uci -q get network.EasyTier.ipaddr)" ] || { uci -q delete network.EasyTier.ipaddr; iface_changed=1; }
				[ -z "$(uci -q get network.EasyTier.netmask)" ] || { uci -q delete network.EasyTier.netmask; iface_changed=1; }
			fi
			[ "$(uci -q get network.EasyTier.device)" = "$tunname" ] || { uci set network.EasyTier.device="$tunname"; iface_changed=1; }
			[ "$(uci -q get network.EasyTier.ifname)" = "$tunname" ] || { uci set network.EasyTier.ifname="$tunname"; iface_changed=1; }
			[ "$iface_changed" = "1" ] && easytier_log "添加网络接口 EasyTier 绑定虚拟接口 ${tunname}，子网掩码: ${interface_netmask:-255.0.0.0}"

			# 防火墙规则
			zone_changed=0
			[ "$(uci -q get firewall.easytierzone)" = "zone" ] || { uci -q delete firewall.easytierzone; uci set firewall.easytierzone='zone'; zone_changed=1; }
			[ "$(uci -q get firewall.easytierzone.input)" = "ACCEPT" ] || { uci set firewall.easytierzone.input='ACCEPT'; zone_changed=1; }
			[ "$(uci -q get firewall.easytierzone.output)" = "ACCEPT" ] || { uci set firewall.easytierzone.output='ACCEPT'; zone_changed=1; }
			[ "$(uci -q get firewall.easytierzone.forward)" = "ACCEPT" ] || { uci set firewall.easytierzone.forward='ACCEPT'; zone_changed=1; }
			[ "$(uci -q get firewall.easytierzone.masq)" = "1" ] || { uci set firewall.easytierzone.masq='1'; zone_changed=1; }
			[ "$(uci -q get firewall.easytierzone.mtu_fix)" = "1" ] || { uci set firewall.easytierzone.mtu_fix='1'; zone_changed=1; }
			[ "$(uci -q get firewall.easytierzone.name)" = "EasyTier" ] || { uci set firewall.easytierzone.name='EasyTier'; zone_changed=1; }
			[ "$(uci -q get firewall.easytierzone.network)" = "EasyTier" ] || { uci set firewall.easytierzone.network='EasyTier'; zone_changed=1; }
			[ "$zone_changed" = "1" ] && easytier_log "添加防火墙规则，放行网络接口 EasyTier 允许出入转发，开启IP动态伪装 MSS钳制"

		else
			easytier_log "自动网络接口配置已禁用，不创建网络接口"
			uci -q delete network.EasyTier >/dev/null 2>&1
			uci -q delete firewall.easytierzone >/dev/null 2>&1
		fi
		
		# 根据 et_forward 访问控制配置，逐项比对后写入/删除防火墙转发规则
		et_forward="$(uci -q get easytier.@easytier[0].et_forward)"
		[ "${et_forward//etfwlan/}" != "$et_forward" ] && _fw_en=1 || _fw_en=0
		manage_forwarding "easytierfwlan" "EasyTier" "lan" "$_fw_en" "允许从虚拟网络 EasyTier 到局域网 lan 的流量"
		[ "${et_forward//etfwwan/}" != "$et_forward" ] && _fw_en=1 || _fw_en=0
		manage_forwarding "easytierfwwan" "EasyTier" "wan" "$_fw_en" "允许从虚拟网络 EasyTier 到广域网 wan 的流量"
		[ "${et_forward//lanfwet/}" != "$et_forward" ] && _fw_en=1 || _fw_en=0
		manage_forwarding "lanfweasytier" "lan" "EasyTier" "$_fw_en" "允许从局域网 lan 到虚拟网络 EasyTier 的流量"
		[ "${et_forward//wanfwet/}" != "$et_forward" ] && _fw_en=1 || _fw_en=0
		manage_forwarding "wanfweasytier" "wan" "EasyTier" "$_fw_en" "允许从广域网 wan 到虚拟网络 EasyTier 的流量"
}

