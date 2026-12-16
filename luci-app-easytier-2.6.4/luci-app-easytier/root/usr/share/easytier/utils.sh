#!/bin/sh
# EasyTier Utility Functions
# Common helper functions for EasyTier init scripts

. /usr/share/easytier/log.sh 2>/dev/null || true

# 获取时区设置
get_tz() {
	SET_TZ=""
	[ -e "/etc/localtime" ] && return
	for tzfile in /etc/TZ /var/etc/TZ; do
		[ -e "$tzfile" ] || continue
		tz="$(cat $tzfile 2>/dev/null)"
	done
	[ -z "$tz" ] && return
	SET_TZ=$tz
}

# 将字符串转为安全的单引号形式，用于拼接 shell 命令参数
shell_quote() {
	printf "'%s'" "$(printf "%s" "$1" | sed "s/'/'\\\\''/g")"
}

# 获取 CPU 架构标识
get_cpu_arch() {
	local cputype=$(uname -ms | tr ' ' '_' | tr '[A-Z]' '[a-z]')
	local cpucore=""

	[ -n "$(echo $cputype | grep -E 'linux.*armv.*')" ] && cpucore="arm"
	[ -n "$(echo $cputype | grep -E 'linux.*armv7.*')" ] && [ -n "$(cat /proc/cpuinfo | grep vfp)" ] && cpucore="armv7"
	[ -n "$(echo $cputype | grep -E 'linux.*aarch64.*|linux.*armv8.*')" ] && cpucore="aarch64"
	[ -n "$(echo $cputype | grep -E 'linux.*86.*')" ] && cpucore="i386"
	[ -n "$(echo $cputype | grep -E 'linux.*86_64.*')" ] && cpucore="x86_64"

	if [ -n "$(echo $cputype | grep -E 'linux.*mips.*')" ]; then
		local mipstype=$(echo -n I | hexdump -o 2>/dev/null | awk '{ print substr($2,6,1); exit}')
		[ "$mipstype" = "0" ] && cpucore="mips" || cpucore="mipsel"
	fi

	echo "$cpucore"
}

# 延迟重载 network/firewall 配置：后台执行，使用带 PID 的原子 mkdir 锁防止重复及残留锁
# 参数: $1=开始日志, $2=完成日志（可为空）
schedule_config_reload() {
	local start_msg="$1"
	local done_msg="$2"
	local lock_dir="/var/lock/easytier_reload.lock.d"

	[ -n "$(uci changes network)" ] || [ -n "$(uci changes firewall)" ] || return 0
	[ -n "$start_msg" ] && easytier_log "$start_msg"

	(
		sleep 5
		# 清理异常退出残留的锁：PID 文件不存在或对应进程已退出
		if [ -d "$lock_dir" ]; then
			old_pid="$(cat "$lock_dir/pid" 2>/dev/null)"
			if [ -z "$old_pid" ] || ! kill -0 "$old_pid" 2>/dev/null; then
				rm -rf "$lock_dir"
			fi
		fi
		if mkdir "$lock_dir" 2>/dev/null; then
			echo "$$" > "$lock_dir/pid"
			trap 'rm -rf "$lock_dir"' EXIT INT TERM
			reloaded=0
			[ -n "$(uci changes network)" ] && uci commit network && /etc/init.d/network reload >/dev/null 2>&1 && reloaded=1
			[ -n "$(uci changes firewall)" ] && uci commit firewall && /etc/init.d/firewall reload >/dev/null 2>&1 && reloaded=1
			[ "$reloaded" = "1" ] && [ -n "$done_msg" ] && easytier_log "$done_msg"
			rm -rf "$lock_dir"
			trap - EXIT INT TERM
		fi
	) &
}

