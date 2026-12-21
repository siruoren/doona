#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# 订阅任务终止 CGI（busybox httpd，仅容器内回环 9528，经 nginx auth_request
# 鉴权后可达）：POST {"name": "..."} → 终止该订阅正在运行的后台导入/更新进程
# （登记时的延迟同步任务 + subsync.sh 同步进程）。只终止本次运行，下个计划点
# 仍会照常更新；永久停止请删除条目或把 enabled 设为 false。
# 始终输出 200，业务结果在 JSON 的 status 字段里（stopped/notfound/error）。
STATE=/var/lib/doona/state

err() {
	printf 'Content-Type: application/json\r\n\r\n{"status":"error","message":"%s"}\n' "$1"
	exit 0
}

[ "$REQUEST_METHOD" = "POST" ] || err 'method not allowed'
read -r BODY
NAME=$(printf '%s' "${BODY:-{\}}" | jq -rj '.name // empty' 2>/dev/null) || err 'invalid json'
case "$NAME" in
''|*[!A-Za-z0-9._-]*) err 'invalid name' ;;
esac

mkdir -p "$STATE"

# 登记时的 5 秒延迟任务（尚未进入同步则直接取消）。
if [ -f "$STATE/subsync-$NAME.pid" ]; then
	kill "$(cat "$STATE/subsync-$NAME.pid")" 2>/dev/null
	rm -f "$STATE/subsync-$NAME.pid"
fi

# 运行中的同步进程（crond 触发或延迟任务已启动的 subsync.sh）。名字含哈希
# 全局唯一，按命令行匹配不会误伤其他订阅。其已派生的短命子进程（抓取 wget
# 等，最长约 90 秒）会成为孤儿自行结束，不影响下次运行。
pkill -f "subsync\.sh sync $NAME" 2>/dev/null

printf 'Content-Type: application/json\r\n\r\n{"status":"stopped","name":"%s"}\n' "$NAME"
