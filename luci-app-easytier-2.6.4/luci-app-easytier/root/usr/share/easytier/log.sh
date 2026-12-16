#!/bin/sh
# EasyTier 日志管理模块
# 所有 EasyTier 相关日志统一写入 /var/log/easytier.log
# 单文件大小上限 1M（1048576 字节），超过后备份到 /var/log/easytier.log.1，
# 原文件清空后继续从头写入（保持文件 inode 不变，避免已重定向的进程丢失日志）

EASYTIER_LOG_FILE="/var/log/easytier.log"
EASYTIER_LOG_ROTATE_FILE="/var/log/easytier.log.1"
EASYTIER_LOG_MAX_SIZE=$((1024 * 1024))
EASYTIER_LOG_CHECK_INTERVAL=5

# 初始化日志目录和日志文件
easytier_log_init() {
	local logfile="${1:-$EASYTIER_LOG_FILE}"

	mkdir -p "$(dirname "$logfile")" 2>/dev/null || true
	[ -f "$logfile" ] || : > "$logfile" 2>/dev/null || true
}

# 获取日志文件当前大小（字节）
easytier_log_size() {
	local logfile="${1:-$EASYTIER_LOG_FILE}"

	[ -f "$logfile" ] || {
		echo 0
		return 0
	}
	wc -c < "$logfile" 2>/dev/null | tr -d '[:space:]'
}

# 日志轮转：超过 1M 时复制为轮转文件，然后清空原文件从头覆写
easytier_log_rotate() {
	local logfile="${1:-$EASYTIER_LOG_FILE}"
	local max_size="${2:-$EASYTIER_LOG_MAX_SIZE}"
	local rotatefile="${logfile}.1"
	local lockdir="${logfile}.lock"
	local size

	[ -f "$logfile" ] || return 0
	size=$(easytier_log_size "$logfile")
	[ "${size:-0}" -gt "$max_size" ] || return 0

	# 使用原子 mkdir 锁避免多个进程同时轮转导致内容错乱
	mkdir "$lockdir" 2>/dev/null || return 0
	size=$(easytier_log_size "$logfile")
	if [ "${size:-0}" -gt "$max_size" ]; then
		if cp -f "$logfile" "$rotatefile" 2>/dev/null; then
			: > "$logfile"
		fi
	fi
	rmdir "$lockdir" 2>/dev/null || true
	return 0
}

# 追加一行日志（自动按需轮转）
easytier_log_append() {
	easytier_log_init
	if [ "$#" -gt 0 ]; then
		printf '%s\n' "$*" >> "$EASYTIER_LOG_FILE"
	else
		cat >> "$EASYTIER_LOG_FILE"
	fi
	easytier_log_rotate
	return 0
}

# 追加带时间戳和 easytier 前缀的日志
easytier_log() {
	easytier_log_append "$(date '+%Y-%m-%d %H:%M:%S') easytier : $*"
}

# 后台循环检查并轮转日志（用于常驻进程持续输出场景）
easytier_log_watch() {
	local interval="${1:-$EASYTIER_LOG_CHECK_INTERVAL}"

	easytier_log_init
	while true; do
		easytier_log_rotate
		sleep "$interval"
	done
}

# 直接执行 log.sh 时提供命令行入口：init / rotate / watch [interval]
if [ "${0##*/}" = "log.sh" ]; then
	case "${1:-rotate}" in
		init)
			easytier_log_init
			;;
		rotate)
			easytier_log_rotate
			;;
		watch)
			easytier_log_watch "${2:-$EASYTIER_LOG_CHECK_INTERVAL}"
			;;
		*)
			echo "Usage: $0 {init|rotate|watch [interval]}" >&2
			exit 1
			;;
	esac
fi
