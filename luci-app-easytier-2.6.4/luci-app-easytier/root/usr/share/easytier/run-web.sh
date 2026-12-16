#!/bin/sh
# EasyTier Web 管理服务运行脚本
# 参数: $1=easytier-web 可执行文件路径, $2=Web 启动参数

. /usr/share/easytier/log.sh

WEB_BIN="$1"
WEB_ARGS="$2"

easytier_log_init
cd /tmp || exit 1

# 后台启动 easytier-web，并将标准输出和错误输出追加到统一日志文件
/bin/sh -c "exec \"$WEB_BIN\" $WEB_ARGS" >> "$EASYTIER_LOG_FILE" 2>&1 &
ET_WEB_PID=$!

# 捕获退出信号，清理 Web 进程
trap 'kill -TERM "$ET_WEB_PID" 2>/dev/null; exit 0' SIGINT SIGTERM EXIT

# 等待 Web 进程退出，保持 procd 实例存活
wait "$ET_WEB_PID"
