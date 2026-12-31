server {
    listen 80;
    listen [::]:80;
    server_name __FRP_DOMAIN__;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/letsencrypt;
    }

    location / {
        return 308 https://$host$request_uri;
    }
}

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name __FRP_DOMAIN__;

    ssl_certificate     __SSL_CERT__;
    ssl_certificate_key __SSL_KEY__;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ciphers         HIGH:!aNULL:!MD5;
    add_header Strict-Transport-Security "max-age=31536000" always;

    # FRP WSS 隧道入口
    location = /~!frp {
        proxy_pass http://127.0.0.1:__BIND_PORT__;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
        proxy_buffering off;
    }

    # 客户端一键安装/管理菜单脚本
    location = /install_server.sh {
        alias __WEB_ROOT__/install_server.sh;
        default_type text/plain;
        charset utf-8;
        add_header Cache-Control "no-store" always;
    }

    # 兼容别名
    location = /frp-install.sh {
        alias __WEB_ROOT__/install_server.sh;
        default_type text/plain;
        charset utf-8;
        add_header Cache-Control "no-store" always;
    }

    # 本地镜像的 FRP 各架构安装包
    location ^~ /packages/ {
        alias __WEB_ROOT__/packages/;
        autoindex off;
        default_type application/octet-stream;
    }

    # 兼容 /frp/ 访问入口
    location = /frp {
        return 301 /;
    }
    location = /frp/ {
        return 301 /;
    }

    # FRP 控制台手机端 API 与持久终端 WebSocket
    location ^~ /console/api/ {
        proxy_pass http://127.0.0.1:7600;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 60s;
    }

    location ~ ^/console/(stream|ws)$ {
        proxy_pass http://127.0.0.1:7600;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
        proxy_buffering off;
    }

    location = /app/frp/latest.json {
        proxy_pass http://127.0.0.1:7600;
        proxy_set_header Host $host;
    }

    # FRP Dashboard 管理面板（自带 Basic Auth）
    location / {
        proxy_pass http://127.0.0.1:__DASH_PORT__;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
    }
}
