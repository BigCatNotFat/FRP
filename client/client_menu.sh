#!/bin/bash
# FRP 客户端快捷安装与管理菜单
# 由服务端部署脚本自动注入服务器地址、版本与认证 Token

frp_client_main() {
  set -euo pipefail

  local SERVER_DOMAIN="__FRP_DOMAIN__"
  local SERVER_PORT="__PUBLIC_HTTPS_PORT__"
  local TOKEN="__AUTH_TOKEN__"
  local FRP_VER="__FRP_VERSION__"
  local PACKAGE_BASE_URL="https://${SERVER_DOMAIN}/packages"

  local CONFIG_DIR="/etc/frp"
  local CONFIG_FILE="${CONFIG_DIR}/frpc.toml"
  local SERVICE_FILE="/etc/systemd/system/frpc.service"
  local FRPC_BIN="/usr/bin/frpc"

  # 支持 bash <(curl ...) 与 curl | bash 两种方式的交互输入
  local TTY_FD=0
  if [ ! -t 0 ] && [ -r /dev/tty ]; then
    exec 3</dev/tty
    TTY_FD=3
  fi

  prompt_read() {
    local prompt_text="$1"
    local var_name="$2"
    local val=""
    read -r -u "$TTY_FD" -p "$prompt_text" val || true
    printf -v "$var_name" '%s' "$val"
  }

  use_sudo() {
    if [ "$(id -u)" -eq 0 ]; then
      "$@"
    else
      command -v sudo >/dev/null 2>&1 || { echo "❌ 需要 root 权限或安装 sudo 后重试。"; exit 1; }
      sudo "$@"
    fi
  }

  require_cmd() {
    command -v "$1" >/dev/null 2>&1 || { echo "❌ 缺少依赖命令: $1"; exit 1; }
  }

  detect_arch() {
    local m bits
    m="$(uname -m 2>/dev/null || echo unknown)"
    bits="$(getconf LONG_BIT 2>/dev/null || echo 0)"
    if [ "$bits" = "32" ]; then
      case "$m" in
        aarch64|arm64|armv8l) echo "arm"; return 0 ;;
      esac
    fi
    case "$m" in
      x86_64|amd64) echo "amd64" ;;
      aarch64|arm64) echo "arm64" ;;
      armv8l|armv7l|armv6l|armv7|arm) echo "arm" ;;
      i386|i686) echo "386" ;;
      *) echo "unknown"; return 1 ;;
    esac
  }

  is_configured() {
    [ -f "$CONFIG_FILE" ] && [ -f "$SERVICE_FILE" ] && [ -x "$FRPC_BIN" ]
  }

  frpc_works() {
    [ -x "$FRPC_BIN" ] && "$FRPC_BIN" -v >/dev/null 2>&1
  }

  svc_active() {
    systemctl is-active frpc >/dev/null 2>&1
  }

  svc_enabled() {
    systemctl is-enabled frpc >/dev/null 2>&1
  }

  get_cfg_value() {
    local key="$1"
    [ -f "$CONFIG_FILE" ] || return 1
    awk -v k="$key" '
      $0 ~ "^[[:space:]]*"k"[[:space:]]*=" {
        v=$0
        sub("^[[:space:]]*"k"[[:space:]]*=[[:space:]]*", "", v)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
        gsub(/^"/, "", v)
        gsub(/"$/, "", v)
      }
      END { if (v != "") print v }
    ' "$CONFIG_FILE" 2>/dev/null | tail -n 1
  }

  random_port() {
    local p
    if [ -r /dev/urandom ] && command -v od >/dev/null 2>&1; then
      p="$(od -An -N2 -tu2 /dev/urandom | tr -d ' ')"
    else
      p="$RANDOM"
    fi
    echo "$((6000 + (p % 59001)))"
  }

  install_frpc_from_server() {
    require_cmd curl
    require_cmd tar
    local arch archive url tmp
    arch="$(detect_arch)" || { echo "❌ 不支持的 CPU 架构: $(uname -m 2>/dev/null || echo unknown)"; return 1; }
    archive="frp_${FRP_VER}_linux_${arch}.tar.gz"
    url="${PACKAGE_BASE_URL}/${archive}"
    tmp="$(mktemp -d)"
    echo ">>> 检测到架构: ${arch} (uname -m=$(uname -m), LONG_BIT=$(getconf LONG_BIT 2>/dev/null || echo unknown))"
    echo ">>> 正在从服务器下载: ${url}"
    if ! (
      cd "$tmp"
      curl -fSL --connect-timeout 15 --max-time 180 "$url" -o "$archive"
      tar -zxf "$archive"
      cd "frp_${FRP_VER}_linux_${arch}"
      use_sudo cp frpc "$FRPC_BIN"
      use_sudo chmod +x "$FRPC_BIN"
    ); then
      rm -rf "$tmp"
      echo "❌ 从服务器下载或解压 frpc 失败，请检查网络或服务端镜像包。"
      return 1
    fi
    rm -rf "$tmp"
    echo "✅ frpc v$("$FRPC_BIN" -v 2>/dev/null || echo "$FRP_VER") 已安装到 ${FRPC_BIN}"
  }

  write_config_and_service() {
    local remote_port="$1"
    local proxy_name
    proxy_name="$(hostname 2>/dev/null || echo "node-${remote_port}")"

    use_sudo mkdir -p "$CONFIG_DIR"

    use_sudo tee "$CONFIG_FILE" >/dev/null <<EOF
serverAddr = "${SERVER_DOMAIN}"
serverPort = ${SERVER_PORT}
auth.method = "token"
auth.token = "${TOKEN}"
transport.protocol = "wss"
transport.tls.serverName = "${SERVER_DOMAIN}"

[[proxies]]
name = "${proxy_name}-ssh"
type = "tcp"
localIP = "127.0.0.1"
localPort = 22
remotePort = ${remote_port}
EOF
    use_sudo chmod 600 "$CONFIG_FILE"

    use_sudo tee "$SERVICE_FILE" >/dev/null <<EOF
[Unit]
Description=FRP Client Tunnel Service
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${FRPC_BIN} -c ${CONFIG_FILE}
Restart=always
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF

    use_sudo systemctl daemon-reload
    use_sudo systemctl enable frpc >/dev/null 2>&1
  }

  action_install() {
    require_cmd systemctl
    local rp=""
    if is_configured; then
      local existing_rp
      existing_rp="$(get_cfg_value remotePort || true)"
      echo "ℹ️  检测到本机已安装 FRP 通道（当前远程端口: ${existing_rp:-未知}）。"
      local overwrite=""
      prompt_read "是否覆盖重新安装/更新？(y/N): " overwrite
      case "$overwrite" in
        y|Y)
          rp="$existing_rp"
          ;;
        *)
          use_sudo systemctl enable frpc >/dev/null 2>&1 || true
          use_sudo systemctl restart frpc
          echo "✅ 已保持现有配置并确保服务运行中。"
          return 0
          ;;
      esac
    fi

    install_frpc_from_server

    local input_port=""
    while true; do
      if [ -n "$rp" ]; then
        prompt_read "请输入远程 SSH 映射端口 [回车复用 ${rp}]: " input_port
        if [ -z "$input_port" ]; then
          break
        fi
      else
        prompt_read "请输入远程 SSH 映射端口 [留空随机分配 6000-65000]: " input_port
        if [ -z "$input_port" ]; then
          rp="$(random_port)"
          echo ">>> 已随机分配远程端口: ${rp}"
          break
        fi
      fi
      if [[ "$input_port" =~ ^[0-9]+$ ]] && [ "$input_port" -ge 1024 ] && [ "$input_port" -le 65535 ]; then
        rp="$input_port"
        echo ">>> 使用指定远程端口: ${rp}"
        break
      else
        echo "❌ 端口无效，请输入 1024-65535 之间的数字。"
      fi
    done

    write_config_and_service "$rp"
    use_sudo systemctl restart frpc

    sleep 1
    echo ""
    if svc_active; then
      echo "✅ 通道安装完成，frpc 已启动并设置为开机自启！"
    else
      echo "⚠️  配置已写入，但 frpc 启动异常，请选 5 查看状态和日志。"
    fi
    echo "🔑 SSH 跳板连接命令："
    echo "   ssh -J root@${SERVER_DOMAIN} -p ${rp} <本机用户名>@127.0.0.1"
  }

  action_restart() {
    if ! is_configured; then
      echo "❌ 尚未安装通道，请先按 1 安装。"
      return 0
    fi
    use_sudo systemctl restart frpc
    sleep 1
    if svc_active; then
      echo "✅ frpc 服务已重启并运行正常。"
    else
      echo "⚠️  重启后服务未处于运行状态，请按 5 查看日志。"
    fi
  }

  action_stop() {
    if ! is_configured; then
      echo "❌ 尚未安装通道，无需停止。"
      return 0
    fi
    use_sudo systemctl stop frpc || true
    echo "✅ frpc 服务已停止。"
  }

  action_purge() {
    echo "⚠️  即将停止服务并彻底删除 frpc 程序、配置文件及 systemd 服务。"
    local ans=""
    prompt_read "确认删除？(y/N): " ans
    case "$ans" in
      y|Y)
        use_sudo systemctl stop frpc >/dev/null 2>&1 || true
        use_sudo systemctl disable frpc >/dev/null 2>&1 || true
        use_sudo rm -f "$SERVICE_FILE" "$CONFIG_FILE" "$FRPC_BIN"
        use_sudo rmdir "$CONFIG_DIR" >/dev/null 2>&1 || true
        use_sudo systemctl daemon-reload >/dev/null 2>&1 || true
        echo "✅ 已停止并彻底删除 FRP 客户端程序及相关配置。"
        ;;
      *)
        echo "已取消。"
        ;;
    esac
  }

  action_status() {
    echo ""
    echo "================ FRP 通道状态 ================"
    if is_configured; then
      local rp sa sp
      rp="$(get_cfg_value remotePort || true)"
      sa="$(get_cfg_value serverAddr || true)"
      sp="$(get_cfg_value serverPort || true)"
      echo "📦 安装状态: 已安装"
      if frpc_works; then
        echo "🏷️  程序版本: $("$FRPC_BIN" -v 2>/dev/null || echo 未知)"
      else
        echo "⚠️  程序状态: 异常（可能架构不匹配，建议按 1 重装）"
      fi
      if svc_active; then
        echo "🟢 运行状态: active (running)"
      else
        echo "🔴 运行状态: inactive (stopped)"
      fi
      if svc_enabled; then
        echo "🚀 开机自启: enabled"
      else
        echo "⏸️  开机自启: disabled"
      fi
      echo "🌐 服务端:   ${sa:-$SERVER_DOMAIN}:${sp:-$SERVER_PORT} (WSS)"
      echo "🚪 远程端口: ${rp:-未解析}"
      if [ -n "$rp" ]; then
        echo "🔑 SSH 命令: ssh -J root@${sa:-$SERVER_DOMAIN} -p ${rp} <本机用户名>@127.0.0.1"
      fi
      echo "---------------- 最近 15 行日志 ----------------"
      use_sudo journalctl -u frpc -n 15 --no-pager 2>/dev/null || true
    else
      echo "📦 安装状态: 未安装"
      echo "🟡 运行状态: -"
    fi
    echo "=============================================="
  }

  show_header() {
    local st="未安装"
    if is_configured; then
      if svc_active; then
        local rp
        rp="$(get_cfg_value remotePort || true)"
        st="🟢 运行中 (端口: ${rp:-?})"
      else
        st="🔴 已停止"
      fi
    fi
    echo ""
    echo "=============================================="
    echo "      FRP 内网穿透客户端快捷菜单 (v${FRP_VER})"
    echo "  服务器: ${SERVER_DOMAIN} | 状态: ${st}"
    echo "=============================================="
    echo "  1) 快速安装通道（自动识别架构+服务器直下+开机自启）"
    echo "  2) 重启服务"
    echo "  3) 停止服务"
    echo "  4) 停止并删除程序"
    echo "  5) 查看状态"
    echo "  0) 退出"
    echo "=============================================="
  }

  while true; do
    show_header
    local choice=""
    prompt_read "请输入功能编号 [0-5]: " choice
    case "$choice" in
      1) action_install ;;
      2) action_restart ;;
      3) action_stop ;;
      4) action_purge ;;
      5) action_status ;;
      0) echo "已退出。"; break ;;
      *) echo "❌ 无效选项，请输入 0-5。" ;;
    esac
    echo ""
    local pause=""
    prompt_read "按回车键返回菜单..." pause
  done
}

frp_client_main "$@"
