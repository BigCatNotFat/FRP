#!/bin/bash
# FRP 服务端一键部署脚本（frps + Nginx WSS + Let's Encrypt sslip.io HTTPS + 客户端本地镜像分发）
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "❌ 请使用 root 权限运行本脚本（如 sudo bash server/deploy_server.sh）。"
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# ================= 配置区域（支持环境变量覆盖） =================
FRP_VERSION="${FRP_VERSION:-0.73.0}"
SERVER_IP="${SERVER_IP:-$(curl -fsS --connect-timeout 10 https://api.ipify.org 2>/dev/null || hostname -I | awk '{print $1}')}"
DEFAULT_DOMAIN="frp.${SERVER_IP//./-}.sslip.io"
FRP_DOMAIN="${FRP_DOMAIN:-$DEFAULT_DOMAIN}"
PUBLIC_HTTPS_PORT="${PUBLIC_HTTPS_PORT:-443}"

BIND_PORT="${BIND_PORT:-7000}"
DASH_PORT="${DASH_PORT:-7501}"
DASH_USER="${DASH_USER:-admin}"
DASH_PWD="${DASH_PWD:-}"

WEB_ROOT="${WEB_ROOT:-/var/www/frp}"
ACME_ROOT="/var/www/letsencrypt"
TOKEN_FILE="/etc/frp/.frps_token"
DASH_PWD_FILE="/etc/frp/.frps_dashboard_pwd"
FORCE_RESET_TOKEN="${FORCE_RESET_TOKEN:-0}"
ACME_EMAIL="${ACME_EMAIL:-}"
# ================================================================

echo "========================================================"
echo "  FRP 服务端一键部署 (v${FRP_VERSION})"
echo "  公网 IP: ${SERVER_IP}"
echo "  访问域名: ${FRP_DOMAIN}"
echo "========================================================"

echo ">>> [1/6] 安装基础依赖 (nginx / certbot / curl / openssl)..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq nginx certbot curl openssl tar

detect_host_arch() {
  case "$(uname -m)" in
    x86_64|amd64) echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    armv7l|armv6l|arm) echo "arm" ;;
    i386|i686) echo "386" ;;
    *) echo "amd64" ;;
  esac
}

load_or_generate_secret() {
  local file_path="$1"
  local grep_re="$2"
  local gen_cmd="$3"

  if [ -f "$file_path" ] && [ -s "$file_path" ]; then
    cat "$file_path"
    return 0
  fi
  if [ -f /etc/frp/frps.toml ]; then
    local v
    v="$(grep -E "$grep_re" /etc/frp/frps.toml 2>/dev/null | head -n 1 | sed -E 's/^[^=]+=[[:space:]]*"?([^"[:space:]]+)"?.*$/\1/' || true)"
    if [ -n "$v" ]; then
      printf '%s\n' "$v" > "$file_path"
      chmod 600 "$file_path"
      echo "$v"
      return 0
    fi
  fi
  local new_v
  new_v="$(eval "$gen_cmd")"
  printf '%s\n' "$new_v" > "$file_path"
  chmod 600 "$file_path"
  echo "$new_v"
}

echo ">>> [2/6] 准备认证 Token 与 Dashboard 密码..."
mkdir -p /etc/frp "$WEB_ROOT/packages" "$ACME_ROOT"
if [ "$FORCE_RESET_TOKEN" = "1" ]; then
  rm -f "$TOKEN_FILE"
fi
AUTH_TOKEN="$(load_or_generate_secret "$TOKEN_FILE" '^[[:space:]]*auth\.token[[:space:]]*=' 'openssl rand -hex 16')"
if [ -z "$DASH_PWD" ]; then
  DASH_PWD="$(load_or_generate_secret "$DASH_PWD_FILE" '^[[:space:]]*webServer\.password[[:space:]]*=' 'openssl rand -hex 8')"
else
  printf '%s\n' "$DASH_PWD" > "$DASH_PWD_FILE"
  chmod 600 "$DASH_PWD_FILE"
fi

echo ">>> [3/6] 同步 FRP v${FRP_VERSION} 全架构安装包到 ${WEB_ROOT}/packages/ ..."
FRP_VERSION="$FRP_VERSION" WEB_ROOT="$WEB_ROOT" bash "${REPO_ROOT}/scripts/sync_packages.sh"

echo ">>> [4/6] 安装并启动 frps (v${FRP_VERSION})..."
HOST_ARCH="$(detect_host_arch)"
FRPS_ARCHIVE="${WEB_ROOT}/packages/frp_${FRP_VERSION}_linux_${HOST_ARCH}.tar.gz"
TMPD="$(mktemp -d)"
tar -zxf "$FRPS_ARCHIVE" -C "$TMPD"
systemctl stop frps 2>/dev/null || true
install -m 755 "${TMPD}/frp_${FRP_VERSION}_linux_${HOST_ARCH}/frps" /usr/bin/frps
rm -rf "$TMPD"

cat > /etc/frp/frps.toml <<EOF
bindAddr = "127.0.0.1"
bindPort = ${BIND_PORT}
proxyBindAddr = "127.0.0.1"
auth.method = "token"
auth.token = "${AUTH_TOKEN}"

# Dashboard 仅监听本机，由 Nginx HTTPS 反代对外提供
webServer.addr = "127.0.0.1"
webServer.port = ${DASH_PORT}
webServer.user = "${DASH_USER}"
webServer.password = "${DASH_PWD}"
EOF
chmod 600 /etc/frp/frps.toml

cat > /etc/systemd/system/frps.service <<EOF
[Unit]
Description=FRP Server Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Restart=always
RestartSec=5s
ExecStart=/usr/bin/frps -c /etc/frp/frps.toml

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable frps >/dev/null 2>&1
systemctl restart frps

echo ">>> [5/6] 申请/检查 Let's Encrypt HTTPS 证书 (${FRP_DOMAIN})..."
SSL_CERT="/etc/letsencrypt/live/${FRP_DOMAIN}/fullchain.pem"
SSL_KEY="/etc/letsencrypt/live/${FRP_DOMAIN}/privkey.pem"

if [ ! -s "$SSL_CERT" ] || [ ! -s "$SSL_KEY" ]; then
  cat > /etc/nginx/sites-available/frp <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${FRP_DOMAIN};

    location ^~ /.well-known/acme-challenge/ {
        root ${ACME_ROOT};
    }

    location / {
        return 200 "ACME ready\n";
    }
}
EOF
  rm -f /etc/nginx/sites-enabled/default
  ln -sf /etc/nginx/sites-available/frp /etc/nginx/sites-enabled/frp
  nginx -t
  systemctl enable nginx >/dev/null 2>&1
  systemctl restart nginx

  CERTBOT_ARGS=(certonly --webroot -w "$ACME_ROOT" -d "$FRP_DOMAIN" --non-interactive --agree-tos)
  if [ -n "$ACME_EMAIL" ]; then
    CERTBOT_ARGS+=(-m "$ACME_EMAIL")
  else
    CERTBOT_ARGS+=(--register-unsafely-without-email)
  fi
  certbot "${CERTBOT_ARGS[@]}"
fi

echo ">>> [6/6] 生成客户端快捷菜单脚本并配置 Nginx..."
CLIENT_OUT="${WEB_ROOT}/install_server.sh"
sed \
  -e "s|__FRP_DOMAIN__|${FRP_DOMAIN}|g" \
  -e "s|__PUBLIC_HTTPS_PORT__|${PUBLIC_HTTPS_PORT}|g" \
  -e "s|__AUTH_TOKEN__|${AUTH_TOKEN}|g" \
  -e "s|__FRP_VERSION__|${FRP_VERSION}|g" \
  "${REPO_ROOT}/client/client_menu.sh" > "${CLIENT_OUT}.tmp"

bash -n "${CLIENT_OUT}.tmp"
mv "${CLIENT_OUT}.tmp" "$CLIENT_OUT"
chown root:www-data "$CLIENT_OUT"
chmod 644 "$CLIENT_OUT"

sed \
  -e "s|__FRP_DOMAIN__|${FRP_DOMAIN}|g" \
  -e "s|__SSL_CERT__|${SSL_CERT}|g" \
  -e "s|__SSL_KEY__|${SSL_KEY}|g" \
  -e "s|__BIND_PORT__|${BIND_PORT}|g" \
  -e "s|__DASH_PORT__|${DASH_PORT}|g" \
  -e "s|__WEB_ROOT__|${WEB_ROOT}|g" \
  "${REPO_ROOT}/server/nginx-frp.conf.tpl" > /etc/nginx/sites-available/frp

rm -f /etc/nginx/sites-enabled/default
ln -sf /etc/nginx/sites-available/frp /etc/nginx/sites-enabled/frp
nginx -t
systemctl enable nginx >/dev/null 2>&1
systemctl reload nginx

echo ""
echo "========================================================"
echo "🎉 FRP 服务端部署完成！(frps v${FRP_VERSION})"
echo ""
echo "📊 管理面板: https://${FRP_DOMAIN}/"
echo "👤 用户名:   ${DASH_USER}"
echo "🔑 密  码:   ${DASH_PWD}"
echo ""
echo "📥 在其他机器上执行以下快捷安装命令："
echo "sudo bash -c 'bash <(curl -fsS https://${FRP_DOMAIN}/install_server.sh)'"
echo "========================================================"
