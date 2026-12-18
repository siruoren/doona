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
