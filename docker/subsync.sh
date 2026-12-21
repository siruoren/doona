#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# 订阅同步：抓取订阅 URL → 解析节点链接 → 调 dae 原生 API 分批添加（每批 50 个）。
# 容错：不支持的条目忽略；422 的条目自动丢弃可疑参数后重试；节点名按链接哈希
# 确定，重复添加返回 409 视为已存在。下次运行时清理订阅中已消失的节点。
#
# 配置：/var/lib/doona/subscriptions/<名字>.json
#   {"url": "https://...", "interval_hours": 6, "enabled": true}
# 日志：/var/lib/doona/log/subsync.log；定时由 entrypoint 生成的 crond 执行。
set -e

API=http://127.0.0.1:9527
SUBS=/var/lib/doona/subscriptions
LOG=/var/lib/doona/log/subsync.log
BATCH=50

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG"; }

bearer() { sed -n "s/^[[:space:]]*secret:[[:space:]]*'\([^']*\)'.*/\1/p" /etc/dae/api.dae | head -n 1; }

api_get() { wget -q -O- --header="Authorization: Bearer $TOKEN" "$API$1"; }
api_post() {
	# 非 2xx 时 busybox wget 直接失败并输出到 stderr，此处静默由调用方计数。
	wget -q -O- --header="Authorization: Bearer $TOKEN" --header="Content-Type: application/json" \
		--post-data="$2" "$API$1"
}
api_delete() { wget -q -O- --header="Authorization: Bearer $TOKEN" --method=DELETE "$API$1"; }

# 逐级丢弃非必需参数：1 级去 packetEncoding（Xray 专属，dae 不解析），
# 2 级再去无 TLS 时无意义的 sni/security=none/fp/alpn/flow。
strip_params() {
	_S=$1
	[ "$2" -ge 1 ] && _S=$(printf '%s' "$_S" | sed -E 's/[?&]packetEncoding=[^&]*//g')
	[ "$2" -ge 2 ] && _S=$(printf '%s' "$_S" \
		| sed -E 's/[?&]security=none//g; s/[?&]sni=[^&]*//g; s/[?&]fp=[^&]*//g; s/[?&]alpn=[^&]*//g; s/[?&]flow=[^&]*//g')
	_S=$(printf '%s' "$_S" | sed -E 's/\?&/?/g; s/&$//; s/\?$//; s/\?\?/?/g')
	# 删掉的是首个查询参数时会丢失 ?，把第一个 & 还原成 ?
	case "$_S" in
	*\?*) ;;
	*"&"*) _S=${_S%%"&"*}\?${_S#*"&"} ;;
	esac
	printf '%s' "$_S"
}

add_node() { # $1=订阅名 $2=链接 → 0=新增 1=已存在 2=跳过
	_L=$2
	_HASH=$(printf '%s' "$_L" | md5sum | cut -c1-8)
	# 链接带 # 片段时取片段作名字；没有片段（部分 vmess 链接）不能用整条
	# 链接——${##*#} 不匹配时会返回原串，名字会变成 base64 的 JSON 内容。
	case "$_L" in
	*#*) _FRAG=${_L##*#} ;;
	*) _FRAG='' ;;
	esac
	_NAME=$(printf '%s' "$_FRAG" | tr -c '[:alnum:]._-' '-' | sed -E 's/-+/-/g; s/^-//; s/-$//' | cut -c1-48)
	_NAME="$1-${_NAME:-node}-$_HASH"
	_BODY=$(jq -cn --arg n "$_NAME" --arg l "$_L" '{name: $n, link: $l}')
	if api_post /api/v1/nodes "$_BODY" >/dev/null 2>&1; then
		log "added: $_NAME"
		return 0
	fi
	_LV=1
	while [ "$_LV" -le 2 ]; do
		_S=$(strip_params "$_L" "$_LV")
		[ "$_S" != "$_L" ] || { _LV=$((_LV + 1)); continue; }
		_BODY=$(jq -cn --arg n "$_NAME" --arg l "$_S" '{name: $n, link: $l}')
		if api_post /api/v1/nodes "$_BODY" >/dev/null 2>&1; then
			log "added (params stripped, level $_LV): $_NAME"
			return 0
		fi
		_LV=$((_LV + 1))
	done
	# 已存在（409）或彻底不支持：按哈希查节点名是否存在区分二者
	if printf '%s' "$EXISTING_NAMES" | grep -qxF "$_NAME"; then
		return 1
	fi
	log "skipped (unsupported): $_NAME"
	return 2
}

# provider 化同步（主路径）：整包订阅交给 dae 原生 provider——引擎一次激活
# 带入全部节点（逐个内联添加时每个节点都要全量激活配置，几十个节点要几分钟；
# provider 一次完成），节点名取自订阅内容本身，节点页可看到状态/流量/到期。
# update_interval=0 由本脚本的 cron 控制刷新节奏；cache=true 保留上次抓取
# 内容，断网重启也能加载。
provider_id() { # $1=订阅名 → id（不存在输出空）
	api_get "/api/v1/providers?limit=100" 2>/dev/null \
		| jq -r --arg n "$1" '.providers[]? | select(.kind == "subscription" and .name == $n) | .id' 2>/dev/null | head -n 1
}
provider_url() { # $1=订阅名 → 配置的 url（可能被掩码，仅用于变更比对）
	api_get "/api/v1/providers?limit=100" 2>/dev/null \
		| jq -r --arg n "$1" '.providers[]? | select(.kind == "subscription" and .name == $n) | .url_redacted // ""' 2>/dev/null | head -n 1
}
migrate_inline() { # $1=订阅名：删除该订阅名下旧的内联节点（一次性迁移，best-effort）
	_IDS=$(api_get "/api/v1/nodes?limit=1000" 2>/dev/null \
		| jq -r --arg p "$1-" '.nodes[]? | select(.name | startswith($p)) | .id' 2>/dev/null)
	_N=0
	for _ID in $_IDS; do
		[ -n "$_ID" ] || continue
		api_delete "/api/v1/nodes/$_ID" >/dev/null 2>&1 && _N=$((_N + 1))
	done
	log "migrated: $_N old inline nodes removed for $1"
}

sync() { # $1=订阅名
	_F="$SUBS/$1.json"
	[ -f "$_F" ] || { log "no config for $1"; return 1; }
	_URL=$(jq -r '.url // empty' "$_F")
	[ -n "$_URL" ] || { log "no url in $1"; return 1; }
	log "== sync $1 begin =="

	_PID=$(provider_id "$1")
	if [ -n "$_PID" ] && [ "$(provider_url "$1")" != "$_URL" ]; then
		api_delete "/api/v1/providers/$_PID" >/dev/null 2>&1 && log "provider url changed, recreated"
		_PID=$(provider_id "$1")
	fi
	if [ -z "$_PID" ]; then
		_BODY=$(jq -cn --arg n "$1" --arg u "$_URL" '{name: $n, kind: "subscription", url: $u, update_interval: 0, cache: true}')
		if api_post /api/v1/providers "$_BODY"; then
			log "provider $1 created, nodes arrive in one activation"
			migrate_inline "$1"
			log "== sync $1 done (provider mode) =="
			return 0
		fi
		log "provider create failed, falling back to inline adds"
	else
		# 已存在：刷新一次（引擎抓取订阅并整包替换节点，消失的节点自动清除）
		if api_post "/api/v1/providers/$_PID/refresh" '{}' >/dev/null 2>&1; then
			log "provider $1 refresh queued (one activation)"
			log "== sync $1 done (provider mode) =="
			return 0
		fi
		log "provider refresh failed, falling back to inline adds"
	fi

	# 兜底：逐个内联添加（provider 能力不可用或引擎拒绝该订阅时）
	_BODY=$(wget -q -O- --timeout=90 "$_URL" 2>/dev/null) || { log "fetch failed: $_URL"; return 1; }
	# 无 scheme 的内容按 base64（含 URL-safe 变体）尝试解码
	if ! printf '%s' "$_BODY" | grep -q '://'; then
		_DEC=$(printf '%s' "$_BODY" | tr '_-' '/+' | base64 -d 2>/dev/null || true)
		printf '%s' "$_DEC" | grep -q '://' && _BODY=$_DEC
	fi
	LINKS=$(printf '%s\n' "$_BODY" \
		| grep -oE '(vless|vmess|trojan|ss|ssr|socks[45]|tuic|juicity|hysteria2|anytls)://[^[:space:]<>"]+' \
		| sort -u)
	[ -n "$LINKS" ] || { log "no proxy links found in $1"; return 1; }
	_COUNT=$(printf '%s\n' "$LINKS" | wc -l)
	log "links: $_COUNT (inline fallback)"

	EXISTING_NAMES=$(api_get "/api/v1/nodes?limit=1000" 2>/dev/null \
		| jq -r --arg p "$1-" '.nodes[]? | select(.name | startswith($p)) | .name' 2>/dev/null || true)

	_OK=0; _DUP=0; _SKIP=0; _N=0
	for _L in $LINKS; do
		add_node "$1" "$_L" && _OK=$((_OK + 1)) || case $? in
			1) _DUP=$((_DUP + 1)) ;;
			2) _SKIP=$((_SKIP + 1)) ;;
		esac
		_N=$((_N + 1))
		# 分批：每 BATCH 个暂停一拍，避免持续打满引擎
		[ $((_N % BATCH)) -eq 0 ] && sleep 1
	done

	# 清理：本订阅名下、当前订阅内容里已消失的节点（best-effort）
	api_get "/api/v1/nodes?limit=1000" 2>/dev/null \
		| jq -r --arg p "$1-" '.nodes[]? | select(.name | startswith($p)) | .id' 2>/dev/null \
		| while read -r _ID; do
			[ -n "$_ID" ] || continue
			api_delete "/api/v1/nodes/$_ID" >/dev/null 2>&1 && log "removed stale node: $_ID"
		done
	log "== sync $1 done (inline fallback): added=$_OK exists=$_DUP skipped=$_SKIP =="
}

case "$1" in
sync)
	TOKEN=$(bearer)
	[ -n "$TOKEN" ] || { log "no api token"; exit 1; }
	# 清掉登记时的延迟任务 PID 文件：同步进程本身已启动，运行状态改由
	# pgrep 判断；残留的 PID 文件会让 /sub 页面误报“导入中”。
	rm -f "/var/lib/doona/state/subsync-$2.pid" 2>/dev/null || true
	sync "$2"
	;;
*)
	echo "usage: subsync.sh sync <name>" >&2
	exit 1
	;;
esac
