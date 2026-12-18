#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# 重建订阅同步 crontab（busybox crond 每分钟重扫 spool 目录，改动约一分钟生效）。
# 配置字段：daily_hour（每天 0-23 点整点执行，UI 自动登记的订阅固定为 1=凌晨一点）
# 优先于 interval_hours（每隔 N 小时，分钟位错开避免订阅间拥挤）。
CRON_DIR=/var/lib/doona/cron
SUBS_DIR=/var/lib/doona/subscriptions
mkdir -p "$CRON_DIR"
: > "$CRON_DIR/doona-subs"
_N=0
for _F in "$SUBS_DIR"/*.json; do
	[ -e "$_F" ] || continue
	_NAME=$(basename "${_F%.json}")
	[ "$(jq -r '.enabled // true' "$_F" 2>/dev/null)" = "true" ] || continue
	_DH=$(jq -r '.daily_hour // empty' "$_F" 2>/dev/null)
	case "$_DH" in
	''|*[!0-9]*) ;;
	0) ;;
	[1-9]|1[0-9]|2[0-3])
		_N=$((_N + 1))
		echo "0 $_DH * * * /usr/local/bin/subsync.sh sync $_NAME" >> "$CRON_DIR/doona-subs"
		continue
		;;
	esac
	_H=$(jq -r '.interval_hours // 6' "$_F" 2>/dev/null)
	case "$_H" in ''|0|*[!0-9]*) continue ;; esac
	_N=$((_N + 1))
	echo "$((_N * 7 % 60)) */$_H * * * /usr/local/bin/subsync.sh sync $_NAME" >> "$CRON_DIR/doona-subs"
done
# 节点集变化监视：任何来源增删节点后（每分钟比对一次哈希）触发配置 reload，
# 使分组 filter 重新求值，新节点自动加入匹配的分组。始终登记，与订阅无关。
echo "* * * * * /usr/local/bin/group-refresh.sh" >> "$CRON_DIR/doona-subs"
# geodata 懒加载：配置引用 geosite/geoip 分类且全量版未安装时（无 .full-geodata
# 标记），每 5 分钟经 dae 原生 API 后台下载并 reload，成功写标记后不再下载。
echo "*/5 * * * * /usr/local/bin/geo-refresh.sh" >> "$CRON_DIR/doona-subs"
