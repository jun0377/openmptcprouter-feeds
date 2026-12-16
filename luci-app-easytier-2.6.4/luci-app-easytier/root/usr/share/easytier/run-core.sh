#!/bin/sh
# EasyTier 核心程序运行脚本
# 参数: $1=easytier-core 可执行文件路径, $2=核心启动参数, $3=日志级别

. /usr/share/easytier/log.sh

CORE_BIN="$1"
CORE_ARGS="$2"
LOG_LEVEL="$3"

[ -n "$LOG_LEVEL" ] || LOG_LEVEL="off"

easytier_log_init
cd /tmp || exit 1

# 后台启动 easytier-core，并将标准输出和错误输出追加到统一日志文件
/bin/sh -c "exec \"$CORE_BIN\" $CORE_ARGS --console-log-level \"$LOG_LEVEL\"" \
	>> "$EASYTIER_LOG_FILE" 2>&1 &
ET_CORE_PID=$!

# 捕获退出信号，清理核心进程
trap 'kill -TERM "$ET_CORE_PID" 2>/dev/null; exit 0' SIGINT SIGTERM EXIT

# 等待核心进程退出，保持 procd 实例存活
wait "$ET_CORE_PID"
