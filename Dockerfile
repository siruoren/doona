# syntax=docker/dockerfile:1
# SPDX-License-Identifier: AGPL-3.0-only
#
# 多阶段构建：第一阶段用 node 完成 Vite 构建（本地无需安装 node/pnpm），
# 第二阶段只保留静态文件与 nginx，镜像内不含任何构建工具。
# 目标平台：linux/amd64、linux/arm64、linux/arm/v7（树莓派 4B 32 位、OpenWrt armv7）、
# linux/arm/v6（OpenWrt 老设备）。多平台构建由 .github/workflows/docker.yml 完成。
FROM node:22-alpine AS build
WORKDIR /src
RUN npm install -g pnpm@11.15.1
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml ./
# pnpm-workspace.yaml 声明了 patchedDependencies，补丁文件必须与安装同时就位。
COPY patches ./patches
RUN pnpm install --frozen-lockfile
COPY . .
RUN pnpm run build

FROM nginx:1.29-alpine AS runtime
COPY --from=build /src/dist /usr/share/nginx/html
COPY docker/default.conf.template /etc/nginx/templates/default.conf.template
# 引擎（honk/dae）原生 API 地址；compose 与运行方可通过环境变量覆盖。
ENV DOONA_BACKEND_URL=http://host.docker.internal:9527
EXPOSE 80
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
	CMD wget -q --spider http://127.0.0.1/index.html || exit 1
