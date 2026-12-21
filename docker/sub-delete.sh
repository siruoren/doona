#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# 订阅条目删除 CGI（busybox httpd，仅容器内回环 9528，经 nginx auth_request
# 鉴权后可达）：POST {"name": "..."} → 删除 ./data/subscriptions/<名字>.json
# → 删除同名 provider（引擎自动整包移除其导入的全部节点）→ 重建 crontab。
# 名字限定登记 CGI 的命名字符，杜绝路径穿越。
# 始终输出 200，业务结果在 JSON 的 status 字段里（deleted/notfound/error）。
SUBS=/var/lib/doona/subscriptions
CRON_GEN=/usr/local/bin/subcron-gen.sh
API=http://127.0.0.1:9527

err() {
	printf 'Content-Type: application/json\r\n\r\n{"status":"error","message":"%s"}\n' "$1"
	exit 0
}

[ "$REQUEST_METHOD" = "POST" ] || err 'method not allowed'
read -r BODY
NAME=$(printf '%s' "${BODY:-{\}}" | jq -rj '.name // empty' 2>/dev/null) || err 'invalid json'
# 名字来自本容器登记（auto-<主机>-<哈希> 等），只放行安全字符；空与含路径
# 分隔符的一律拒绝。
case "$NAME" in
''|*[!A-Za-z0-9._-]*) err 'invalid name' ;;
esac

# 同名 provider 一并删除：节点随 provider 整包移除，无需逐个删。
TOKEN=$(sed -n "s/^[[:space:]]*secret:[[:space:]]*'\([^']*\)'.*/\1/p" /etc/dae/api.dae 2>/dev/null | head -n 1)
_PID=$(wget -q -O- --header="Authorization: Bearer $TOKEN" "$API/api/v1/providers?limit=100" 2>/dev/null \
	| jq -r --arg n "$NAME" '[.providers[]? | select(.kind == "subscription" and .name == $n)][0].id // empty' 2>/dev/null)
_PROV=removed
if [ -n "$_PID" ]; then
	wget -q -O- --header="Authorization: Bearer $TOKEN" --method=DELETE "$API/api/v1/providers/$_PID" >/dev/null 2>&1 || _PROV=remove_failed
else
	_PROV=absent
fi

_CFG="$SUBS/$NAME.json"
if [ -f "$_CFG" ]; then
	rm -f "$_CFG"
	STATUS=deleted
else
	STATUS=notfound
fi

"$CRON_GEN" 2>/dev/null

printf 'Content-Type: application/json\r\n\r\n{"status":"%s","name":"%s","provider":"%s"}\n' "$STATUS" "$NAME" "$_PROV"
