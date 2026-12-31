#!/bin/bash
# FRP 服务端快捷管理菜单
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "❌ 请使用 root 权限运行。"
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

show_server_status() {
  echo ""
  echo "================ FRP 服务端状态 ================"
  echo "📦 frps 版本: $(/usr/bin/frps -v 2>/dev/null || echo 未安装)"
  echo "🟢 frps 状态: $(systemctl is-active frps 2>/dev/null || echo unknown) (自启: $(systemctl is-enabled frps 2>/dev/null || echo unknown))"
  echo "🟢 nginx状态: $(systemctl is-active nginx 2>/dev/null || echo unknown) (自启: $(systemctl is-enabled nginx 2>/dev/null || echo unknown))"
  if [ -f /etc/frp/.frps_token ]; then
    echo "🔑 AuthToken: $(cat /etc/frp/.frps_token)"
  fi
  if [ -f /etc/frp/.frps_dashboard_pwd ]; then
    echo "🔐 面板密码:  $(cat /etc/frp/.frps_dashboard_pwd)"
  fi
  echo "📁 本地镜像包 (/var/www/frp/packages):"
  ls -lh /var/www/frp/packages 2>/dev/null || echo "  (无)"
  echo "================================================"
}

while true; do
  echo ""
  echo "================================================"
  echo "           FRP 服务端快捷管理菜单"
  echo "================================================"
  echo "  1) 查看服务端状态与连接信息"
  echo "  2) 重启 frps 与 nginx"
  echo "  3) 停止 frps 服务"
  echo "  4) 同步/更新 FRP 全架构镜像包"
  echo "  5) 查看 frps 最近 50 行日志"
  echo "  6) 重新运行服务端部署脚本"
  echo "  7) 续期 Let's Encrypt HTTPS 证书"
  echo "  0) 退出"
  echo "================================================"
  read -r -p "请输入选项 [0-7]: " choice
  case "$choice" in
    1) show_server_status ;;
    2)
      systemctl restart frps
      nginx -t && systemctl reload nginx
      echo "✅ frps 与 nginx 已重启/重载。"
      ;;
    3)
      systemctl stop frps || true
      echo "✅ frps 已停止。"
      ;;
    4)
      read -r -p "请输入目标 FRP 版本 [默认 0.73.0]: " ver
      ver="${ver:-0.73.0}"
      FRP_VERSION="$ver" bash "${REPO_ROOT}/scripts/sync_packages.sh"
      ;;
    5)
      journalctl -u frps -n 50 --no-pager
      ;;
    6)
      bash "${REPO_ROOT}/server/deploy_server.sh"
      ;;
    7)
      certbot renew --nginx || certbot renew
      systemctl reload nginx
      ;;
    0) exit 0 ;;
    *) echo "❌ 无效选项。" ;;
  esac
  echo ""
  read -r -p "按回车键继续..." _
done
