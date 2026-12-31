#!/bin/bash
# 从 GitHub 官方 Release 同步 FRP 各架构安装包到服务器本地静态目录
set -euo pipefail

FRP_VERSION="${FRP_VERSION:-0.73.0}"
WEB_ROOT="${WEB_ROOT:-/var/www/frp}"
PKG_DIR="${WEB_ROOT}/packages"
ARCHS=(amd64 arm64 arm)

mkdir -p "$PKG_DIR"

echo ">>> 开始同步 FRP v${FRP_VERSION} 安装包到 ${PKG_DIR} ..."
for arch in "${ARCHS[@]}"; do
  archive="frp_${FRP_VERSION}_linux_${arch}.tar.gz"
  target="${PKG_DIR}/${archive}"
  url="https://github.com/fatedier/frp/releases/download/v${FRP_VERSION}/${archive}"
  if [ -s "$target" ]; then
    echo "  [跳过] 已存在: ${archive}"
  else
    echo "  [下载] ${url}"
    curl -fSL --connect-timeout 15 --max-time 300 "$url" -o "${target}.tmp"
    mv "${target}.tmp" "$target"
    chmod 644 "$target"
  fi
done

chown -R root:www-data "$PKG_DIR" 2>/dev/null || true
chmod 755 "$PKG_DIR"
echo "✅ 所有架构安装包同步完成："
ls -lh "$PKG_DIR"
