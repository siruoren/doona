# syntax=docker/dockerfile:1
# SPDX-License-Identifier: AGPL-3.0-only
#
# 前后端一体镜像：dae 引擎（后端）+ doona Web UI（前端）+ nginx。
# - 第一阶段：node 完成 Vite 构建，产物只有静态文件
# - 第二阶段：从官方 dae 镜像取引擎二进制与 geodata
# - 运行阶段：nginx:stable-alpine 同时托管 UI 与 /api 反代，镜像内无构建工具
# 平台覆盖与 dae 官方镜像一致：amd64 / 386 / arm64 / armv7（树莓派 4B、OpenWrt）。
#
# 持久化统一路径：/var/lib/doona（compose 映射到本地 ./data），
# 子目录 config（dae 配置）、geodata（geoip/geosite，可经 doona 界面更新）、log。
# 镜像内 /etc/dae、/usr/local/share/dae、/var/log/dae 均为指向它的符号链接，
# 首次启动由 entrypoint 播种。
ARG DAE_IMAGE=daeuniverse/dae:2.1.3

# UI 构建固定在构建机平台运行：node:22-alpine 没有 386 变体，且产物是
# 与平台无关的静态文件，目标平台的差异只存在于运行时（dae/nginx 二进制）。
FROM --platform=$BUILDPLATFORM node:22-alpine AS ui-build
WORKDIR /src
RUN npm install -g pnpm@11.15.1
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml ./
# pnpm-workspace.yaml 声明了 patchedDependencies，补丁文件必须与安装同时就位。
COPY patches ./patches
RUN pnpm install --frozen-lockfile
COPY . .
RUN pnpm run build

FROM ${DAE_IMAGE} AS engine

# 对外 SOCKS5 入站：microsocks（MIT，微型 C 实现，仅几十 KB）。
# dae 没有入站支持；此服务的出站流量由 dae 的 wan 侧 eBPF 透明接管，
# 按全局路由规则转发（类似 v2rayA 的 socks5 端口）。源码按 commit 固定并校验。
FROM alpine:3.22 AS socks-build
RUN apk add --no-cache gcc musl-dev make
RUN wget -q -O /tmp/microsocks.tgz \
		https://codeload.github.com/rofl0r/microsocks/tar.gz/98421a21c4adc4c77c0cf3a5d650cc28ad3e0107 \
	&& echo "ce66b1977fecfe6fb11d4b1faffc185a2fc4b98c36093fe15b72042338f59a65  /tmp/microsocks.tgz" | sha256sum -c - \
	&& tar -xzf /tmp/microsocks.tgz -C /tmp \
	&& make -C /tmp/microsocks-98421a21c4adc4c77c0cf3a5d650cc28ad3e0107 \
	&& cp /tmp/microsocks-98421a21c4adc4c77c0cf3a5d650cc28ad3e0107/microsocks /usr/local/bin/

FROM nginx:stable-alpine AS runtime
# 版本戳：CI 传入提交与时间，部署后经 /build-info.txt 核对镜像来源，
# 杜绝"哪个容器跑的是哪个版本"说不清的拼凑状态。本地构建默认 dev。
ARG BUILD_SHA=dev
ARG BUILD_DATE=local
# 引擎与自带 geodata 先放到镜像内的种子目录，首次启动由 entrypoint 复制到数据根。
COPY --from=engine /usr/local/bin/dae /usr/local/bin/dae
COPY --from=engine /usr/local/share/dae/ /opt/doona/geodata/
COPY --from=socks-build /usr/local/bin/microsocks /usr/local/bin/microsocks
RUN printf 'commit=%s\ndate=%s\n' "$BUILD_SHA" "$BUILD_DATE" > /usr/share/nginx/html/build-info.txt
COPY --from=ui-build /src/dist /usr/share/nginx/html
COPY docker/default.conf.template /etc/nginx/templates/default.conf.template
COPY docker/dae-config/ /opt/doona/dae-config/
COPY docker/subsync.sh /usr/local/bin/subsync.sh
COPY docker/subcron-gen.sh /usr/local/bin/subcron-gen.sh
COPY docker/group-refresh.sh /usr/local/bin/group-refresh.sh
COPY docker/geo-refresh.sh /usr/local/bin/geo-refresh.sh
# 订阅登记 CGI：busybox httpd 的文档根（entrypoint 以 /www 启动）。
COPY docker/subsync-register.sh /www/cgi-bin/subsync-register.sh
COPY docker/sub-list.sh /www/cgi-bin/sub-list.sh
COPY docker/sub-delete.sh /www/cgi-bin/sub-delete.sh
COPY docker/sub-stop.sh /www/cgi-bin/sub-stop.sh
# /sub 订阅管理页：列出与删除定时更新条目。
COPY docker/sub.html /usr/share/nginx/html/sub.html
COPY docker/entrypoint.sh /usr/local/bin/doona-entrypoint.sh
# 托管布局要求配置文件不得同组可写/可执行（dae 的 config_write 校验条件）。
# jq 供订阅同步脚本（subsync.sh）解析节点列表与安全构造请求体。
# busybox-extras 提供 httpd（Alpine 的 busybox 基础包不含它），订阅登记/列表/
# 删除 CGI 依赖其 9528 回环监听；缺失时 httpd 静默失败，登记功能整体失效。
# dae 的默认路径（配置 /etc/dae、geodata /usr/local/share/dae、日志 /var/log/dae）
# 全部指向统一数据根，一个本地目录映射即可持久化所有用户状态。
RUN apk add --no-cache jq busybox-extras \
	&& chmod +x /usr/local/bin/doona-entrypoint.sh /usr/local/bin/subsync.sh /usr/local/bin/subcron-gen.sh /usr/local/bin/group-refresh.sh /usr/local/bin/geo-refresh.sh /www/cgi-bin/subsync-register.sh /www/cgi-bin/sub-list.sh /www/cgi-bin/sub-delete.sh /www/cgi-bin/sub-stop.sh \
	&& find /opt/doona/dae-config -type f -exec chmod 0600 {} \; \
	&& find /opt/doona/dae-config -type f -exec chmod 0600 {} \; \
	&& mkdir -p /var/lib/doona \
	&& ln -s /var/lib/doona/config /etc/dae \
	&& ln -s /var/lib/doona/geodata /usr/local/share/dae \
	&& ln -s /var/lib/doona/log /var/log/dae
# 引擎原生 API 在容器内回环监听 9527，仅经 nginx /api 反代访问，不对外暴露。
# Web 端口默认 2026；SOCKS5 入站默认 20170（0 关闭）。
ENV DOONA_UI_PORT=2026
ENV DOONA_SOCKS_PORT=20170
EXPOSE 2026 20170
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
	CMD wget -q --spider "http://127.0.0.1:${DOONA_UI_PORT}/index.html" || exit 1
ENTRYPOINT ["/usr/local/bin/doona-entrypoint.sh"]
