#!/bin/sh
# EasyTier 通断检测脚本
# 由 /etc/init.d/easytier 通过 procd 托管运行

. /usr/share/easytier/log.sh

DEFAULT_CHECK_SECONDS=30

checktime="$(uci -q get easytier.@easytier[0].checktime)"
case "${checktime}" in
	''|*[!0-9]*)
		checktime="${DEFAULT_CHECK_SECONDS}"
		uci -q set easytier.@easytier[0].checktime="${checktime}"
		uci commit easytier
		;;
esac
[ "${checktime}" -le 0 ] && checktime="${DEFAULT_CHECK_SECONDS}"
interval=${checktime}

easytier_log_init

while true; do
	if [ "$(uci -q get easytier.@easytier[0].enabled)" = "1" ]; then
		if [ ! -z "$(uci -q get easytier.@easytier[0].checkip)" ]; then
			online=""
			for ip in $(uci -q get easytier.@easytier[0].checkip); do
				ms=`echo $(/bin/ping -4 $ip -c 2 -w 4 -q) | awk -F '/' '{print $4}'`
				[ ! -z "$ms" ] && easytier_log "通断检测：${ip} 延迟：${ms}ms " && online=1
				[ -z "$ms" ] && easytier_log "通断检测：${ip} 网络中断 "
			done
			
			[ "$online" != "1" ] && easytier_log "通断检测：$(uci -q get easytier.@easytier[0].checkip) 所有指定IP皆无法ping通,重新启动程序！ " && /etc/init.d/easytier restart
		fi
	else
		easytier_log "通断检测：程序已关闭，退出检测 "
		/etc/init.d/easytier restart
		break
	fi
	
	sleep ${interval}
done
