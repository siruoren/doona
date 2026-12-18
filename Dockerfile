# syntax=docker/dockerfile:1
# SPDX-License-Identifier: AGPL-3.0-only
#
# 前后端一体镜像：dae 引擎（后端）+ doona Web UI（前端）+ nginx。
# - 第一阶段：node 完成 Vite 构建，产物只有静态文件
# - 第二阶段：从官方 dae 镜像取引擎二进制与 geodata
# - 运行阶段：nginx:stable-alpine 同时托管 UI 与 /api 反代，镜像内无构建工具
# 平台覆盖与 dae 官方镜像一致：amd64 / 386 / arm64 / armv7（树莓派 4B、OpenWrt）。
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

FROM nginx:stable-alpine AS runtime
COPY --from=engine /usr/local/bin/dae /usr/local/bin/dae
COPY --from=engine /usr/local/share/dae/ /usr/local/share/dae/
COPY --from=ui-build /src/dist /usr/share/nginx/html
COPY docker/default.conf.template /etc/nginx/templates/default.conf.template
COPY docker/dae-config/ /opt/doona/dae-config/
COPY docker/entrypoint.sh /usr/local/bin/doona-entrypoint.sh
# 托管布局要求配置文件不得同组可写/可执行（dae 的 config_write 校验条件）。
RUN chmod +x /usr/local/bin/doona-entrypoint.sh \
	&& find /opt/doona/dae-config -type f -exec chmod 0600 {} \;
# 引擎原生 API 在容器内回环监听 9527，仅经 nginx /api 反代访问，不对外暴露。
ENV DOONA_UI_PORT=80
EXPOSE 80
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
	CMD wget -q --spider "http://127.0.0.1:${DOONA_UI_PORT}/index.html" || exit 1
ENTRYPOINT ["/usr/local/bin/doona-entrypoint.sh"]
