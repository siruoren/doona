#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# geodata 懒加载：仅当配置实际引用 geosite:/geoip: 分类且全量版尚未安装时，
# 才经 dae 原生 POST /api/v1/geodata/update 后台异步下载——引擎自行下载、
# 校验可解析、替换已加载文件并 reload datapath，不阻塞启动、无需重启。
# 成功后写标记 .full-geodata，此后本脚本空转退出，永不再下载更新；
# 失败引擎保留旧文件，由 cron 下一轮重试。
# 扫描范围含安全模式备份（failed-*）：配置引用缺失分类导致 dae 启动失败、
# 被回退为默认配置时，备份仍会触发下载，装好后用户即可在页面修正配置。
API=http://127.0.0.1:9527
CFG=/var/lib/doona/config
GEO_DIR=/var/lib/doona/geodata
LOG=/var/lib/doona/log/subsync.log
MARK=$GEO_DIR/.full-geodata

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] geodata: $*" >> "$LOG"; }

[ -f "$MARK" ] && exit 0
# 配置（含备份）未引用 geodata 分类时不下载
grep -rlsE 'geosite:|geoip:' "$CFG" >/dev/null 2>&1 || exit 0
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
		mkdir -p "$GEO_DIR"
		touch "$MARK"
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
