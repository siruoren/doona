#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# geodata 运行时升级：数据卷里没有全量标记（.full-geosite.dat/.full-geoip.dat）
# 时，调 dae 原生 POST /api/v1/geodata/update——引擎自行下载、校验可解析、
# 替换已加载文件并 reload datapath，运行中的容器即时生效、无需重启。
# 成功后写标记不再重复；失败引擎保留旧文件，由 cron 下一轮重试。标记也可由
# entrypoint 启动级下载写入，二者共用同一套标记。
API=http://127.0.0.1:9527
GEO_DIR=/var/lib/doona/geodata
LOG=/var/lib/doona/log/subsync.log

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] geodata: $*" >> "$LOG"; }
mark() { mkdir -p "$GEO_DIR"; touch "$GEO_DIR/.full-geosite.dat" "$GEO_DIR/.full-geoip.dat"; }

[ -f "$GEO_DIR/.full-geosite.dat" ] && [ -f "$GEO_DIR/.full-geoip.dat" ] && exit 0
TOKEN=$(sed -n "s/^[[:space:]]*secret:[[:space:]]*'\([^']*\)'.*/\1/p" /etc/dae/api.dae 2>/dev/null | head -n 1)
[ -n "$TOKEN" ] || exit 0

RESP=$(wget -q -O- --header="Authorization: Bearer $TOKEN" --header="Content-Type: application/json" \
	--post-data='{}' "$API/api/v1/geodata/update" 2>/dev/null) || { log "update request failed (retry next round)"; exit 0; }
_OP=$(printf '%s' "$RESP" | jq -r '.operation_id // empty' 2>/dev/null)
[ -n "$_OP" ] || { log "update accepted without an operation id"; exit 0; }

# 轮询操作结果（引擎下载+校验+reload 通常在一分钟内），最长 90 秒。
_N=0
while [ "$_N" -lt 18 ]; do
	sleep 5
	_S=$(wget -q -O- --header="Authorization: Bearer $TOKEN" "$API/api/v1/operations/$_OP" 2>/dev/null \
		| jq -r '.status // empty' 2>/dev/null)
	case "$_S" in
	succeeded)
		mark
		log "full geodata installed, datapath reloaded"
		exit 0
		;;
	failed)
		log "geodata update failed, engine kept the old files (retry next round)"
		exit 0
		;;
	esac
	_N=$((_N + 1))
done
log "geodata update still running after 90s; next round will poll again after a fresh request"
