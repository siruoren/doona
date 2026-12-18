#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# 订阅条目列表 CGI（busybox httpd，仅容器内回环 9528，经 nginx auth_request
# 鉴权后可达）：GET 输出全部 URL 订阅条目的 JSON 数组，/sub 页面展示用。
SUBS=/var/lib/doona/subscriptions

printf 'Content-Type: application/json\r\nCache-Control: no-store\r\n\r\n'
printf '['
_SEP=''
for _F in "$SUBS"/*.json; do
	[ -e "$_F" ] || continue
	_NAME=$(basename "${_F%.json}")
	_ITEM=$(jq -c --arg n "$_NAME" '{name: $n, url: .url, daily_hour: .daily_hour, interval_hours: .interval_hours, enabled: (.enabled // true)}' "$_F" 2>/dev/null) || continue
	printf '%s%s' "$_SEP" "$_ITEM"
	_SEP=','
done
printf ']\n'
