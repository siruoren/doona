#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# 节点集变化监视：dae 的分组 filter 在配置加载时求值，节点增删后需触发一次
# 配置 reload 才会重新求值、把匹配的节点收进分组。本脚本由 crond 每分钟调用
# （subcron-gen.sh 登记）。覆盖所有节点来源（UI 添加、批量导入、订阅同步）。
#
# 为避免加剧后端繁忙窗口（dae 对每个节点创建都会激活一个新 generation，订阅
# 同步逐个加节点的几分钟里 API 频繁 503），本脚本要求哈希连续两轮一致才触发
# 一次 reload——订阅同步收敛后只 reload 一次，不在同步中途反复 reload。
API=http://127.0.0.1:9527
STATE=/var/lib/doona/state
LOG=/var/lib/doona/log/subsync.log
HASH_FILE=$STATE/nodes-hash
CAND=$STATE/nodes-candidate

TOKEN=$(sed -n "s/^[[:space:]]*secret:[[:space:]]*'\([^']*\)'.*/\1/p" /etc/dae/api.dae 2>/dev/null | head -n 1)
[ -n "$TOKEN" ] || exit 0
mkdir -p "$STATE" "${LOG%/*}"

_LIST=$(wget -q -O- --header="Authorization: Bearer $TOKEN" "$API/api/v1/nodes?limit=1000" 2>/dev/null) || exit 0
_CUR=$(printf '%s' "$_LIST" | jq -r '[.nodes[]?.name] | sort | join("\n")' 2>/dev/null | md5sum | cut -d' ' -f1)
[ -n "$_CUR" ] || exit 0

# 与已生效基线一致：节点集没变，空转退出。
if [ -f "$HASH_FILE" ] && [ "$(cat "$HASH_FILE")" = "$_CUR" ]; then
	rm -f "$CAND"
	exit 0
fi

# 首次运行（或状态文件丢失）只建立基线不触发 reload：启动时的配置加载已
# 反映当前节点集，无需额外 reload。
if [ ! -f "$HASH_FILE" ]; then
	printf '%s\n' "$_CUR" > "$HASH_FILE"
	rm -f "$CAND"
	exit 0
fi

# 稳定窗：记录候选哈希，两轮一致（节点集不再变化）才继续；仍在上变化则刷新
# 候选并等待下一轮。
if [ -f "$CAND" ] && [ "$(cat "$CAND")" = "$_CUR" ]; then
	: # 已连续两轮一致，继续触发 reload
else
	printf '%s\n' "$_CUR" > "$CAND"
	exit 0
fi

if wget -q -O- --header="Authorization: Bearer $TOKEN" --header="Content-Type: application/json" \
	--post-data='{}' "$API/api/v1/operations/reload" >/dev/null 2>&1; then
	printf '%s\n' "$_CUR" > "$HASH_FILE"
	rm -f "$CAND"
	echo "[$(date '+%Y-%m-%d %H:%M:%S')] nodes changed, reload triggered (groups re-evaluated)" >> "$LOG"
	exit 0
fi
# reload 失败（后端繁忙或配置问题）：不改哈希，下一轮继续重试；反复失败会
# 记录在 subsync.log 中供排查。
echo "[$(date '+%Y-%m-%d %H:%M:%S')] nodes changed but reload failed, will retry" >> "$LOG"
exit 1
