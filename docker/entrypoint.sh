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

# geodata：数据卷里没有全量版标记时（首次启动或仍是镜像自带的精简种子——缺
# gfw/telegram 等分类，会导致含 code gfw/telegram 的策略提交失败）每次启动
# 自动下载全量版升级。直连 GitHub 失败改走 ghproxy 前缀；两者都失败回落
# 镜像内种子，保证服务可用。下载发生在 dae 启动之前，dae 装载的即是全量版。
# 下载成功写入标记（.full-<文件名>），下次启动不再重复；运行中的容器由
# geo-refresh.sh（cron 登记）经 dae 原生 API 完成同样的升级并即时 reload。
# 粗检内容非 HTML：ghproxy 类前缀失效时返回网页，不能当作 geodata 安装。
GEO_DIR=/usr/local/share/dae
GEO_DATA=/var/lib/doona/geodata
ensure_geo() { # $1=文件名 $2=直连下载地址
	[ -f "$GEO_DIR/$1" ] && [ -f "$GEO_DATA/.full-$1" ] && return 0
	if wget -q -T 120 -O "$GEO_DIR/$1.tmp" "$2" 2>/dev/null \
		|| wget -q -T 120 -O "$GEO_DIR/$1.tmp" "https://ghproxy.com/$2" 2>/dev/null; then
		if [ "$(head -c 1 "$GEO_DIR/$1.tmp")" = "<" ]; then
			rm -f "$GEO_DIR/$1.tmp"
			echo "geodata: download returned a web page, keeping existing $1" >&2
		else
			mv "$GEO_DIR/$1.tmp" "$GEO_DIR/$1"
			touch "$GEO_DATA/.full-$1"
			echo "geodata: installed full $1"
			return 0
		fi
	else
		rm -f "$GEO_DIR/$1.tmp"
	fi
	[ -f "$GEO_DIR/$1" ] || { cp -a "/opt/doona/geodata/$1" "$GEO_DIR/$1"; echo "geodata: using bundled seed $1" >&2; }
}
ensure_geo geosite.dat https://github.com/v2fly/domain-list-community/releases/latest/download/geosite.dat
ensure_geo geoip.dat https://github.com/v2fly/geoip/releases/latest/download/geoip.dat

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

# 订阅同步定时器：crontab 由 subcron-gen.sh 重建（entrypoint 与登记 CGI 共用），
# busybox crond 每分钟重扫 spool 目录，修改 interval_hours/daily_hour/enabled
# 后约一分钟生效。UI 解析订阅 URL 时经 /subscription-sync 自动登记（每天凌晨
# 一点更新，配置写入 ./data/subscriptions/<名字>.json）。
CRON_DIR=/var/lib/doona/cron
SUBS_DIR=/var/lib/doona/subscriptions
mkdir -p "$CRON_DIR" "$SUBS_DIR"
/usr/local/bin/subcron-gen.sh
[ -s "$CRON_DIR/doona-subs" ] && crond -b -c "$CRON_DIR" 2>/dev/null || true

# 订阅登记 CGI：busybox httpd 只绑容器内回环 9528，经 nginx /subscription-sync
# 反代（auth_request 鉴权）访问，外部无法直达。
httpd -f -p 127.0.0.1:9528 -h /www >/dev/null 2>&1 &
HTTPD_PID=$!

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

# 必须经官方镜像的 docker-entrypoint.sh 启动：它会先把 /etc/nginx/templates/
# default.conf.template 用 envsubst 渲染成实际配置（注入 DOONA_UI_PORT）。
# 直接启动 nginx 会跳过渲染，只加载镜像自带的默认配置——/api 反代不会生效。
# 先于 dae 启动：dae 的安全模式检测有 20 秒宽限期，页面不必等它。
/docker-entrypoint.sh nginx -g 'daemon off;' &
NGINX_PID=$!

# dae 启动兜底（安全模式）：配置引用了 dat 里不存在的 geosite/geoip 分类等
# 错误时，dae 会在启动数秒内 FATAL 退出，容器随之退出——socks5 与页面全部
# 不可用，用户也无法经页面修正。此处等待 20 秒宽限期：dae 在期内退出，则把
# 损坏配置整体备份到数据卷（failed-<时间戳>），回退为镜像内置默认配置
# （routing 留空、不引用任何分类）重启 dae，保证服务必定能启动；用户在 doona
# 配置页修正规则重新保存即可，节点与订阅由 subsync 自动补回。宽限期内仍存活
# （大规则集优化较慢）则不做任何干预，此后退出仍走容器退出路径。
DAE_CFG=/etc/dae/config.dae
dae_start() { dae run -c "$DAE_CFG" & DAE_PID=$!; }
dae_start
_N=0
while [ "$_N" -lt 20 ]; do
	kill -0 "$DAE_PID" 2>/dev/null || break
	sleep 1
	_N=$((_N + 1))
done
if ! kill -0 "$DAE_PID" 2>/dev/null; then
	wait "$DAE_PID" 2>/dev/null
	_RC=$?
	_BACKUP="/var/lib/doona/config/failed-$(date +%Y%m%d%H%M%S)"
	mkdir -p "$_BACKUP"
	cp -a "$DAE_CFG" /etc/dae/config.d "$_BACKUP/"
	cp -a /opt/doona/dae-config/config.dae "$DAE_CFG"
	rm -rf /etc/dae/config.d
	cp -a /opt/doona/dae-config/config.d /etc/dae/config.d
	chmod 0600 "$DAE_CFG" /etc/dae/config.d/*
	echo "dae exited at startup (rc=$_RC); broken config backed up to $_BACKUP, default config restored" >&2
	dae_start
fi

# dae 退出（如配置校验失败）时结束 nginx，让容器随之退出以暴露故障。
( while kill -0 "$DAE_PID" 2>/dev/null; do sleep 5; done; kill "$NGINX_PID" 2>/dev/null ) &

	term() {
		kill "$DAE_PID" "$NGINX_PID" "${SOCKS_PID:-}" "${HTTPD_PID:-}" 2>/dev/null || true
	}
trap term INT TERM

set +e
wait "$NGINX_PID"
RC=$?
term
exit "$RC"
