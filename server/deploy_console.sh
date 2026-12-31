#!/bin/bash
# 部署 FRP 控制台手机端后端服务 (frp-console.service)
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "❌ 请使用 root 权限运行。"
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="/opt/frp-console"
FRP_DOMAIN="${FRP_DOMAIN:-frp.193-22-152-186.sslip.io}"

echo ">>> 安装 Python venv 依赖..."
export DEBIAN_FRONTEND=noninteractive
apt-get install -y -qq python3-venv python3-pip

mkdir -p "$APP_DIR" /var/lib/frp-console
chmod 700 /var/lib/frp-console
cp "${SCRIPT_DIR}/console_backend.py" "${APP_DIR}/console_backend.py"
chmod 755 "${APP_DIR}/console_backend.py"

if [ ! -x "${APP_DIR}/venv/bin/python" ]; then
  python3 -m venv "${APP_DIR}/venv"
fi

echo ">>> 安装 aiohttp / asyncssh / cryptography..."
"${APP_DIR}/venv/bin/pip" install --quiet --upgrade pip
"${APP_DIR}/venv/bin/pip" install --quiet aiohttp asyncssh cryptography

cat > /etc/systemd/system/frp-console.service <<EOF
[Unit]
Description=FRP Console Mobile Backend Service
After=network-online.target frps.service
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=${APP_DIR}
Environment="FRP_DOMAIN=${FRP_DOMAIN}"
Environment="CONSOLE_HOST=127.0.0.1"
Environment="CONSOLE_PORT=7600"
ExecStart=${APP_DIR}/venv/bin/python ${APP_DIR}/console_backend.py
Restart=always
RestartSec=3s

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable frp-console >/dev/null 2>&1
systemctl restart frp-console
sleep 1
systemctl is-active frp-console
echo "✅ frp-console.service 已启动 (127.0.0.1:7600)"
