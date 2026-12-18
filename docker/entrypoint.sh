#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# 前后端一体启动：dae 后台运行，nginx 前台常驻；dae 退出则结束容器。
set -e

# 统一数据根（compose 映射到本地 ./data）：首次启动播种默认配置与 geodata；
# geodata 可经 doona 界面更新，更新结果随卷持久化。
mkdir -p /var/lib/doona/config /var/lib/doona/geodata /var/lib/doona/log
if [ ! -f /etc/dae/config.dae ]; then
	cp -a /opt/doona/dae-config/. /var/lib/doona/config/
fi
if [ ! -f /usr/local/share/dae/geoip.dat ]; then
	cp -a /opt/doona/geodata/. /var/lib/doona/geodata/
fi

# 后端 token 管理（token 模式 + config_write，关闭匿名访问）。优先级：
#   1. compose 环境变量 DOONA_API_TOKEN
#   2. api.dae 中人工配置的 secret（尊重手工编辑）
#   3. 数据目录持久化的自动生成 token（首次启动随机生成，跨重启复用）
API_DAE=/etc/dae/api.dae
TOKEN_FILE=/var/lib/doona/token
CONFIGURED=$(sed -n "s/^[[:space:]]*secret:[[:space:]]*'\([^']*\)'.*/\1/p" "$API_DAE" | head -n 1)
if [ -n "$DOONA_API_TOKEN" ]; then
	# dae 要求 secret 为可见 ASCII 且不含空白与逗号。清洗手工值：去掉包裹的
	# 引号（旧版 compose 插值不剥 ${VAR:-'x'} 的引号）、剔除空白，异常则终止暴露配置错误。
	TOKEN=$DOONA_API_TOKEN
	# 剥掉首尾成对的引号（旧版 compose 插值不剥 ${VAR:-'x'} 的引号）。
	TOKEN=${TOKEN#\'}; TOKEN=${TOKEN%\'}
	TOKEN=${TOKEN#\"}; TOKEN=${TOKEN%\"}
	TOKEN=$(printf '%s' "$TOKEN" | tr -d ' \t')
	case "$TOKEN" in
	*,*|*\'*|*\"*) echo 'DOONA_API_TOKEN contains a comma or quote' >&2; exit 1 ;;
	esac
	[ -n "$TOKEN" ] || { echo 'DOONA_API_TOKEN is empty' >&2; exit 1; }
elif [ -n "$CONFIGURED" ]; then
	TOKEN=$CONFIGURED
elif [ -s "$TOKEN_FILE" ]; then
	TOKEN=$(cat "$TOKEN_FILE")
else
	TOKEN=$(tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 24)
	[ -n "$TOKEN" ] || TOKEN="dae$(date +%s)"
	(umask 077 && printf '%s\n' "$TOKEN" > "$TOKEN_FILE")
fi

# token 需要变化时改写 api.dae：写入 secret 与 config_write、移除匿名 loopback
# （token 模式下匿名放行会绕过校验）。保留人工编辑的其他行。
if [ "$TOKEN" != "$CONFIGURED" ]; then
	sed -i "/^[[:space:]]*allow_anonymous_loopback:/d" "$API_DAE"
	sed -i "/^[[:space:]]*config_write:/d" "$API_DAE"
	if grep -q "^[[:space:]]*secret:" "$API_DAE"; then
		sed -i "s|^[[:space:]]*secret:[[:space:]].*|    secret: '$TOKEN'|" "$API_DAE"
	else
		sed -i "s|^[[:space:]]*listen:[[:space:]].*|&\n    secret: '$TOKEN'|" "$API_DAE"
	fi
	sed -i "s|^[[:space:]]*secret:[[:space:]].*|&\n    config_write: true|" "$API_DAE"
	# sed -i 经临时文件改名，可能丢失受限权限；托管布局要求 0600。
	chmod 0600 "$API_DAE"
fi

# token 自动填充到 doona 登录页：生成 doona-token.js 并注入 index.html。
# 仅限信任的局域网使用；页面访问者即可读取该 token。
TOKEN=${TOKEN//\\/\\\\}
TOKEN=${TOKEN//\"/\\\"}
printf 'window.__DOONA_TOKEN__="%s";\n' "$TOKEN" > /usr/share/nginx/html/doona-token.js
if ! grep -q doona-token.js /usr/share/nginx/html/index.html; then
	sed -i 's#</head>#<script src="./doona-token.js"></script></head>#' /usr/share/nginx/html/index.html
fi

# 订阅同步定时器：每个 ./data/subscriptions/<名字>.json 生成一行 crontab，
# busybox crond 每分钟重扫 spool 目录，修改 interval_hours/enabled 后约一分钟生效。
CRON_DIR=/var/lib/doona/cron
SUBS_DIR=/var/lib/doona/subscriptions
mkdir -p "$CRON_DIR" "$SUBS_DIR"
: > "$CRON_DIR/doona-subs"
_N=0
for _F in "$SUBS_DIR"/*.json; do
	[ -e "$_F" ] || continue
	_NAME=$(basename "${_F%.json}")
	[ "$(jq -r '.enabled // true' "$_F" 2>/dev/null)" = "true" ] || continue
	_H=$(jq -r '.interval_hours // 6' "$_F" 2>/dev/null)
	case "$_H" in ''|0) continue ;; esac
	_N=$((_N + 1))
	echo "$((_N * 7 % 60)) */$_H * * * /usr/local/bin/subsync.sh sync $_NAME" >> "$CRON_DIR/doona-subs"
done
[ -s "$CRON_DIR/doona-subs" ] && crond -b -c "$CRON_DIR" 2>/dev/null || true

# 首次同步：等 API 就绪后立即拉一遍订阅，不必等首个定时点。
if [ -s "$CRON_DIR/doona-subs" ]; then
	(
		sleep 15
		for _F in "$SUBS_DIR"/*.json; do
			[ -e "$_F" ] || continue
			/usr/local/bin/subsync.sh sync "$(basename "${_F%.json}")" || true
		done
	) >/dev/null 2>&1 &
fi

# 对外 SOCKS5 入站：LAN 设备把代理指向 <设备IP>:$DOONA_SOCKS_PORT，其转发的
# 出站流量被 dae wan 侧 eBPF 接管，按全局路由规则转发（可选用户名/密码认证，
# 两者需同时设置）。端口设为 0 关闭。
if [ "${DOONA_SOCKS_PORT:-20170}" != "0" ]; then
	SOCKS_ARGS="-i 0.0.0.0 -p ${DOONA_SOCKS_PORT:-20170}"
	[ -n "$DOONA_SOCKS_USER" ] && SOCKS_ARGS="$SOCKS_ARGS -u $DOONA_SOCKS_USER"
	[ -n "$DOONA_SOCKS_PASS" ] && SOCKS_ARGS="$SOCKS_ARGS -P $DOONA_SOCKS_PASS"
	microsocks $SOCKS_ARGS &
	SOCKS_PID=$!
fi

dae run -c /etc/dae/config.dae &
DAE_PID=$!

# 必须经官方镜像的 docker-entrypoint.sh 启动：它会先把 /etc/nginx/templates/
# default.conf.template 用 envsubst 渲染成实际配置（注入 DOONA_UI_PORT）。
# 直接启动 nginx 会跳过渲染，只加载镜像自带的默认配置——/api 反代不会生效。
/docker-entrypoint.sh nginx -g 'daemon off;' &
NGINX_PID=$!

# dae 退出（如配置校验失败）时结束 nginx，让容器随之退出以暴露故障。
( while kill -0 "$DAE_PID" 2>/dev/null; do sleep 5; done; kill "$NGINX_PID" 2>/dev/null ) &

term() {
	kill "$DAE_PID" "$NGINX_PID" "${SOCKS_PID:-}" 2>/dev/null || true
}
trap term INT TERM

set +e
wait "$NGINX_PID"
RC=$?
term
exit "$RC"
