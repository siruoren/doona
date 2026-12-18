#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# 订阅 URL 自动登记 CGI（busybox httpd，仅容器内回环 9528，经 nginx auth_request
# 鉴权后可达）：POST {"url": "..."} → 写入 ./data/subscriptions/<名字>.json
# （daily_hour=1，每天凌晨一点自动更新）→ 重建 crontab → 后台立即同步导入。
# 始终输出 200，业务结果在 JSON 的 status 字段里（registered/exists/error）。
SUBS=/var/lib/doona/subscriptions
CRON_GEN=/usr/local/bin/subcron-gen.sh
SUBSYNC=/usr/local/bin/subsync.sh

err() {
	printf 'Content-Type: application/json\r\n\r\n{"status":"error","message":"%s"}\n' "$1"
	exit 0
}

[ "$REQUEST_METHOD" = "POST" ] || err 'method not allowed'
read -r BODY
URL=$(printf '%s' "${BODY:-{\}}" | jq -rj '.url // empty' 2>/dev/null) || err 'invalid json'
# 只接受 http(s) 目标，且不允许出现换行（jq -j 输出可能携带，写入配置文件前剔除）。
case "$URL" in
http://*|https://*) ;;
*) err 'invalid url' ;;
esac
case "$URL" in
*"
"*|*"	"*) err 'invalid url' ;;
esac

# 名字：主机名净化 + URL 哈希，确定性命名使重复登记幂等。
_HOST=$(printf '%s' "$URL" | sed -E 's#^https?://##; s#[/:?#].*##' | tr -c '[:alnum:]._-' '-' | sed -E 's/-+/-/g; s/^-//; s/-$//' | cut -c1-32)
_HASH=$(printf '%s' "$URL" | md5sum | cut -c1-8)
_NAME="auto-${_HOST:-sub}-${_HASH}"

mkdir -p "$SUBS" /var/lib/doona/log
_CFG="$SUBS/$_NAME.json"
if [ ! -f "$_CFG" ]; then
	jq -n --arg u "$URL" '{url: $u, daily_hour: 1, enabled: true}' > "$_CFG.tmp" && mv "$_CFG.tmp" "$_CFG" || err 'write failed'
	chmod 0600 "$_CFG"
	STATUS=registered
else
	STATUS=exists
fi

# 重建 crontab；crond 若尚未运行（此前无任何订阅）则拉起。
"$CRON_GEN" 2>/dev/null
pgrep crond >/dev/null 2>&1 || crond -b -c /var/lib/doona/cron 2>/dev/null

# 新登记的订阅立即后台同步一次，不必等凌晨一点。
if [ "$STATUS" = "registered" ]; then
	( sleep 5; "$SUBSYNC" sync "$_NAME" ) >/dev/null 2>&1 &
fi

printf 'Content-Type: application/json\r\n\r\n{"status":"%s","name":"%s"}\n' "$STATUS" "$_NAME"
