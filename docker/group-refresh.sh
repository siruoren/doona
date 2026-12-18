#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# 节点集变化监视：dae 的分组 filter 在配置加载时求值，节点增删后需触发一次
# 配置 reload 才会重新求值、把匹配的节点收进分组。本脚本由 crond 每分钟调用
# （subcron-gen.sh 登记）：比对节点列表哈希与上次记录，变化则调
# POST /api/v1/operations/reload。覆盖所有节点来源（UI 添加、批量导入、订阅同步）。
API=http://127.0.0.1:9527
STATE=/var/lib/doona/state
LOG=/var/lib/doona/log/subsync.log
HASH_FILE=$STATE/nodes-hash

TOKEN=$(sed -n "s/^[[:space:]]*secret:[[:space:]]*'\([^']*\)'.*/\1/p" /etc/dae/api.dae 2>/dev/null | head -n 1)
[ -n "$TOKEN" ] || exit 0
mkdir -p "$STATE" "${LOG%/*}"

_LIST=$(wget -q -O- --header="Authorization: Bearer $TOKEN" "$API/api/v1/nodes?limit=1000" 2>/dev/null) || exit 0
_CUR=$(printf '%s' "$_LIST" | jq -r '[.nodes[]?.name] | sort | join("\n")' 2>/dev/null | md5sum | cut -d' ' -f1)
[ -n "$_CUR" ] || exit 0

_OLD=''
if [ -f "$HASH_FILE" ]; then
	_OLD=$(cat "$HASH_FILE")
	[ "$_OLD" = "$_CUR" ] && exit 0
else
	# 首次运行（或状态文件丢失）只建立基线不触发 reload：启动时的配置加载
	# 已反映当前节点集，无需额外 reload。
	printf '%s\n' "$_CUR" > "$HASH_FILE"
	exit 0
fi

if wget -q -O- --header="Authorization: Bearer $TOKEN" --header="Content-Type: application/json" \
	--post-data='{}' "$API/api/v1/operations/reload" >/dev/null 2>&1; then
	printf '%s\n' "$_CUR" > "$HASH_FILE"
	[ -n "$_OLD" ] && echo "[$(date '+%Y-%m-%d %H:%M:%S')] nodes changed, reload triggered (groups re-evaluated)" >> "$LOG"
	exit 0
fi
# reload 失败：不改哈希，下一分钟自动重试；持续失败通常是配置本身有问题，
# 会反复记录在 subsync.log 中供排查。
echo "[$(date '+%Y-%m-%d %H:%M:%S')] nodes changed but reload failed, will retry" >> "$LOG"
exit 1
