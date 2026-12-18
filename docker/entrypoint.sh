#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-only
# 前后端一体启动：dae 后台运行，nginx 前台常驻；dae 退出则结束容器。
set -e

# 首次启动（或映射目录为空时）播种默认配置；映射到本地后可人工修改。
if [ ! -f /etc/dae/config.dae ]; then
	mkdir -p /etc/dae
	cp -a /opt/doona/dae-config/. /etc/dae/
fi

dae run -c /etc/dae/config.dae &
DAE_PID=$!

nginx -g 'daemon off;' &
NGINX_PID=$!

# dae 退出（如配置校验失败）时结束 nginx，让容器随之退出以暴露故障。
( while kill -0 "$DAE_PID" 2>/dev/null; do sleep 5; done; kill "$NGINX_PID" 2>/dev/null ) &

term() {
	kill "$DAE_PID" "$NGINX_PID" 2>/dev/null || true
}
trap term INT TERM

set +e
wait "$NGINX_PID"
RC=$?
term
exit "$RC"
