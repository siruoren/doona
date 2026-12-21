#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# 订阅条目列表 CGI（busybox httpd，仅容器内回环 9528，经 nginx auth_request
# 鉴权后可达）：GET 输出全部 URL 订阅条目的 JSON 数组，/sub 页面展示用。
# 每条目附带节点统计：node_count=该订阅 provider 导入的节点数，
# alive_count=其中探测延迟已测得（latency_ms 非空）的节点数。
SUBS=/var/lib/doona/subscriptions
API=http://127.0.0.1:9527

TOKEN=$(sed -n "s/^[[:space:]]*secret:[[:space:]]*'\([^']*\)'.*/\1/p" /etc/dae/api.dae 2>/dev/null | head -n 1)

# provider 名 → id 映射与节点按 provider_id 的计数各取一次，循环内只做 jq 过滤。
_PROVS=$(wget -q -O- --header="Authorization: Bearer $TOKEN" "$API/api/v1/providers?limit=100" 2>/dev/null || true)
_NODES=$(wget -q -O- --header="Authorization: Bearer $TOKEN" "$API/api/v1/nodes?limit=1000" 2>/dev/null || true)

printf 'Content-Type: application/json\r\nCache-Control: no-store\r\n\r\n'
printf '['
_SEP=''
for _F in "$SUBS"/*.json; do
	[ -e "$_F" ] || continue
	_NAME=$(basename "${_F%.json}")
	_ID=$(printf '%s' "$_PROVS" | jq -r --arg n "$_NAME" '[.providers[]? | select(.kind == "subscription" and .name == $n)][0].id // empty' 2>/dev/null)
	if [ -n "$_ID" ]; then
		_COUNT=$(printf '%s' "$_NODES" | jq -r --arg p "$_ID" '[.nodes[]? | select(.provider_id == $p)] | length' 2>/dev/null)
		_ALIVE=$(printf '%s' "$_NODES" | jq -r --arg p "$_ID" '[.nodes[]? | select(.provider_id == $p and .latency_ms != null)] | length' 2>/dev/null)
	else
		_COUNT=0; _ALIVE=0
	fi
	# 后台导入/更新进程是否正在运行（页面据此显示终止按钮）。
	if pgrep -f "subsync\.sh sync $_NAME" >/dev/null 2>&1 || [ -f "/var/lib/doona/state/subsync-$_NAME.pid" ]; then
		_RUN=true
	else
		_RUN=false
	fi
	_ITEM=$(jq -c --arg n "$_NAME" --argjson nc "${_COUNT:-0}" --argjson ac "${_ALIVE:-0}" --argjson run "$_RUN" \
		'{name: $n, url: .url, daily_hour: .daily_hour, interval_hours: .interval_hours, enabled: (.enabled // true), node_count: $nc, alive_count: $ac, running: $run}' "$_F" 2>/dev/null) || continue
	printf '%s%s' "$_SEP" "$_ITEM"
	_SEP=','
done
printf ']\n'
