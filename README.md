# FRP 内网穿透一键部署与客户端快捷管理套件

基于 **FRP (`v0.73.0`) + Nginx WSS (443) + Let's Encrypt (`sslip.io`)** 的 SSH 内网穿透服务端与客户端一体化项目。

## 特性

- **服务端一键部署**：自动安装 `frps`、配置 `Nginx` 443 WSS 反向代理与 `Let's Encrypt` 可信 HTTPS 证书，开启 Dashboard 管理面板。
- **全架构本地镜像分发**：服务端自动同步 `amd64` / `arm64` / `arm` 三个主流 Linux 架构的 FRP 安装包到本地静态目录，客户端无需访问 GitHub，全部程序直接从服务端高速下载。
- **客户端快捷按键菜单**：一条命令直达交互式菜单，自动识别架构（兼容 64 位内核 + 32 位用户态）、配置 `systemd` 开机自启。
- **安全隔离设计**：`frps` 监听端口、代理映射端口与 Dashboard 均只绑定 `127.0.0.1`，控制连接走 HTTPS/WSS 443，内网 SSH 通过服务端跳板访问（`ssh -J`）。

## 项目结构

```text
FRP/
├── server/
│   ├── deploy_server.sh     # 服务端一键部署（frps + Nginx + Let's Encrypt + 镜像包 + 客户端脚本生成）
│   ├── manage_server.sh     # 服务端快捷管理菜单
│   └── nginx-frp.conf.tpl   # Nginx WSS 443 / Dashboard / 静态包分发配置模板
├── client/
│   └── client_menu.sh       # 客户端快捷按键菜单模板
├── scripts/
│   └── sync_packages.sh     # 同步 FRP 各架构官方安装包到服务端 /var/www/frp/packages/
└── README.md
```

## 快速开始

### 1. 客户端快捷安装（在需要穿透的内网机器上执行）

```bash
sudo bash -c 'bash <(curl -fsS https://frp.193-22-152-186.sslip.io/install_server.sh)'
```

运行后会打开快捷按键菜单：

| 按键 | 功能说明 |
| :---: | :--- |
| `1` | **快速安装通道**：自动识别架构，从 `193` 服务器直接下载 `frpc`，自动配置 `systemd` 并开启开机自启 |
| `2` | **重启服务**：重启 `frpc.service` |
| `3` | **停止服务**：停止 `frpc.service` |
| `4` | **停止并删除程序**：停止、取消自启并彻底清理 `frpc` 二进制、配置与服务文件 |
| `5` | **查看状态**：查看运行状态、自启状态、版本、远程端口、SSH 连接命令及最近日志 |
| `0` | **退出** |

配置完成后，使用跳板命令登录内网机器：

```bash
ssh -J root@frp.193-22-152-186.sslip.io -p <分配的远程端口> <内网用户名>@127.0.0.1
```

### 2. 服务端一键部署（在新的公网 Linux 服务器上执行）

```bash
git clone https://github.com/BigCatNotFat/FRP.git
cd FRP
sudo bash server/deploy_server.sh
```

支持通过环境变量自定义参数：

```bash
sudo FRP_DOMAIN="frp.193-22-152-186.sslip.io" \
     FRP_VERSION="0.73.0" \
     DASH_USER="admin" \
     DASH_PWD="your-password" \
     bash server/deploy_server.sh
```

### 3. 服务端快捷管理菜单

```bash
sudo bash server/manage_server.sh
```
