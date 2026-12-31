#!/bin/bash
# v2bx-caddy-enhanced 面板后端：服务器已装宝塔或 1Panel 时，复用面板自带的 Web 服务。
# 80/443 被面板的 Nginx/OpenResty 占用时，由它做 TLS 终止，VMess 路径反代到 V2bX。
# 本文件只被入口脚本 source，不会单独执行。

BT_PANEL=/www/server/panel
BT_PY=$BT_PANEL/pyenv/bin/python3
BT_NGINX=/www/server/nginx/sbin/nginx
BT_VHOST=/www/server/panel/vhost/nginx
BT_CERT_DIR=/www/server/panel/vhost/cert
BT_WWWROOT=/www/wwwroot
BT_SITE_CREATED=''

OP_BASE=/opt/1panel
OP_OPENRESTY_CONF=$OP_BASE/apps/openresty/openresty/conf
OP_WWWROOT=$OP_BASE/www/sites
OP_NGINX_BIN=''
PANEL_KIND=''       # bt | 1panel | ''

# ---- 探测 ----
bt_detected() { [ -d "$BT_PANEL" ] && [ -x "$BT_NGINX" ]; }

openresty_bin() {
    local d
    for d in /opt/1panel/apps/openresty/openresty/bin /usr/local/openresty/bin /usr/local/openresty/nginx/sbin /usr/sbin; do
        [ -x "$d/openresty" ] && { command -v openresty >/dev/null 2>&1 || true; echo "$d/openresty"; return 0; }
        [ -x "$d/nginx" ] && { echo "$d/nginx"; return 0; }
    done
    if command -v openresty >/dev/null 2>&1; then command -v openresty; return 0; fi
    return 1
}

panel_detected() {
    if bt_detected; then PANEL_KIND=bt; return 0; fi
    if [ -d "$OP_OPENRESTY_CONF" ]; then PANEL_KIND=1panel; return 0; fi
    PANEL_KIND=''
    return 1
}

# 找出监听 80/443 的面板。返回 0 表示找到了，PANEL_KIND 被设置。
panel_owns_web_ports() {
    local l80 l443
    l80=$(port_listener 80); l443=$(port_listener 443)
    case "$l80 $l443" in
        *nginx*|*openresty*) ;;
        *) return 1 ;;
    esac
    panel_detected
}

# ---- 通用：反代配置片段 ----
# 返回 location 块，把代理路径转到 V2bX；WebSocket 升级头必须显式传递。
proxy_locations() {  # 内部端口 路径...
    local port=$1 path; shift
    for path in "$@"; do
        cat <<EOF
    location ${path} {
        proxy_pass http://127.0.0.1:${port};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
    }
EOF
    done
}

DEFAULT_PROXY_PATHS='/ws /xray /vless /vmess /trojan /hysteria /grpc'
all_proxy_paths() { echo "$DEFAULT_PROXY_PATHS ${EXTRA_PROXY_PATHS:-}"; }

# ---- 宝塔 ----
bt_cli() { "$BT_PY" "$BT_PANEL/tools.py" "$@"; }

# bt_create_site 域名：优先用面板 CLI 建站（面板里能看到），失败则直接写配置
bt_create_site() {
    local domain=$1
    if [ -f "$BT_VHOST/$domain.conf" ]; then
        info "宝塔站点 $domain 已存在，沿用。"
        return 0
    fi
    info "在宝塔面板中新建站点 $domain ..."
    # 先尝试面板 CLI（不同版本参数不同，两种都试）
    if bt_cli site --name "$domain" --path "$BT_WWWROOT/$domain" --type PHP --version 0 \
        --port 80 --ps "V2bX disguise" >/dev/null 2>&1 ||
       bt_cli site "$domain" "$BT_WWWROOT/$domain" 0 80 >/dev/null 2>&1; then
        [ -f "$BT_VHOST/$domain.conf" ] && return 0
    fi
    # CLI 没生成配置：直接创建站点目录 + 最小配置，后续 bt_write_site_config 会重写
    warn '面板 CLI 未生成站点配置，改为直接创建站点目录和配置文件。'
    mkdir -p "$BT_WWWROOT/$domain" "$BT_VHOST" || return 1
    chown www:www "$BT_WWWROOT/$domain" 2>/dev/null || true
    # 写一个最小 server 块占位，让 bt_write_site_config 能找到并重写
    printf 'server {\n    listen 80;\n    server_name %s;\n    root %s;\n}\n' \
        "$domain" "$BT_WWWROOT/$domain" >"$BT_VHOST/$domain.conf" || return 1
    BT_SITE_CREATED=$domain
    [ -f "$BT_VHOST/$domain.conf" ]
}

# bt_write_site_config 域名 对外端口 内部端口
# 重写站点的 nginx 配置：80 跳转到对外端口、对外端口做 TLS + 反代 + 伪装页。
bt_write_site_config() {
    local domain=$1 ext_port=$2 int_port=$3 transport=${4:-ws} conf="$BT_VHOST/$domain.conf" backup proxy_block=""
    [ -f "$conf" ] || { warn "找不到站点配置 $conf"; return 1; }
    backup="$conf.v2bx-bak.$(date +%Y%m%d%H%M%S)"
    cp -a "$conf" "$backup"
    local cert_dir="$BT_CERT_DIR/$domain"
    mkdir -p "$cert_dir" "$BT_WWWROOT/$domain"
    write_disguise_page "$BT_WWWROOT/$domain"
    chown -R www:www "$BT_WWWROOT/$domain" 2>/dev/null || true
    [ "$transport" = ws ] && proxy_block=$(proxy_locations "$int_port" $(all_proxy_paths))
    {
        cat <<EOF
# 由 v2bx-caddy-enhanced 生成（原配置备份：$(basename "$backup")）
server {
    listen 80;
    listen [::]:80;
    server_name ${domain};
    return 301 https://\$host:${ext_port}\$request_uri;
}

server {
    listen ${ext_port} ssl;
    listen [::]:${ext_port} ssl;
    http2 on;
    server_name ${domain};

    ssl_certificate ${cert_dir}/fullchain.pem;
    ssl_certificate_key ${cert_dir}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384;
    ssl_prefer_server_ciphers off;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    root ${BT_WWWROOT}/${domain};
    index index.html;
    server_tokens off;

    access_log /www/wwwlogs/${domain}.log;
    error_log /www/wwwlogs/${domain}.error.log;

    add_header X-Content-Type-Options nosniff;
    add_header X-Frame-Options SAMEORIGIN;

${proxy_block}

    location / {
        try_files \$uri \$uri/ /index.html;
    }

    location ~ /\. {
        deny all;
    }
}
EOF
    } >"$conf"
    "$BT_NGINX" -t >/dev/null 2>&1 || {
        "$BT_NGINX" -t 2>&1 | tail -n 6 >&2
        cp -a "$backup" "$conf"
        warn 'nginx 配置校验失败，已恢复原配置。'
        return 1
    }
    info '宝塔站点配置已更新。'
}

bt_apply() {
    "$BT_NGINX" -s reload >/dev/null 2>&1 || systemctl reload nginx 2>/dev/null || "$BT_NGINX" >/dev/null 2>&1
    sleep 2
    port_listener "$1" | grep -qE 'nginx'
}

# bt_setup 域名 对外端口 内部端口 → 0
bt_setup() {
    local domain=$1 ext_port=$2 int_port=$3 transport=${4:-ws}
    step '--- 配置宝塔站点 ---'
    info '检测到宝塔面板，将复用面板的 Nginx 做伪装站。'
    bt_create_site "$domain" || die '无法在宝塔中新建站点。可以在面板里手动新建一个绑定该域名的纯静态站点后重试。'
    cert_deliver "$domain" "$BT_CERT_DIR/$domain/fullchain.pem" "$BT_CERT_DIR/$domain/privkey.pem"
    chown www:www "$BT_CERT_DIR/$domain/"*.pem 2>/dev/null || true
    bt_write_site_config "$domain" "$ext_port" "$int_port" "$transport" || die '写入宝塔站点配置失败。'
    bt_apply "$ext_port" || { "$BT_NGINX" -t 2>&1 | tail -n 5 >&2; die 'Nginx 重载失败或未监听站点端口。'; }
    # 面板防火墙放行对外端口
    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd --permanent --add-port="${ext_port}/tcp" >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1 || true
    elif command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
        ufw allow "${ext_port}/tcp" >/dev/null 2>&1 || true
    fi
    if [ "$transport" = tcp ]; then
        info "宝塔站点已生效：https://${domain}:${ext_port}（伪装页；V2bX 在 ${int_port} 直接提供 TLS）"
    else
        info "宝塔站点已生效：https://${domain}:${ext_port} → 127.0.0.1:${int_port}"
    fi
}

# ---- 1Panel ----
# 找到 1Panel 的 OpenResty 容器名（可能被用户改名，按镜像名和挂载目录两种方式找）
op_container() {
    command -v docker >/dev/null 2>&1 || return 1
    docker ps --format '{{.Names}}\t{{.Image}}' 2>/dev/null |
        awk -F'\t' '/openresty/ { print $1; exit }'
}

op_runs_in_docker() { [ -n "$(op_container)" ]; }

# 1Panel 的 OpenResty 通常运行在容器里，用 docker exec 执行；没有容器时用宿主机二进制
op_exec() {
    local c
    if c=$(op_container) && [ -n "$c" ]; then
        docker exec "$c" "$@"
    else
        local bin
        bin=$(openresty_bin) || return 1
        "$bin" "$@"
    fi
}

op_test_config() {
    local c
    if c=$(op_container) && [ -n "$c" ]; then
        docker exec "$c" openresty -t
    else
        local bin
        bin=$(openresty_bin) || return 1
        "$bin" -t
    fi
}

op_reload() {
    local c
    if c=$(op_container) && [ -n "$c" ]; then
        docker exec "$c" openresty -s reload
    else
        local bin
        bin=$(openresty_bin) || return 1
        "$bin" -s reload
    fi
}

# op_setup 域名 对外端口 内部端口 → 0
# 1Panel 的站点目录约定：www/sites/<站点名>/index/ 放网页，conf.d/<站点名>.conf 放配置。
op_setup() {
    local domain=$1 ext_port=$2 int_port=$3 transport=${4:-ws} site_dir conf conf_d index_dir proxy_block=""
    step '--- 配置 1Panel 站点 ---'
    info '检测到 1Panel，将复用它的 OpenResty 做伪装站。'
    site_dir="$OP_WWWROOT/$domain"
    index_dir="$site_dir/index"
    conf_d="$OP_OPENRESTY_CONF/conf.d"
    conf="$conf_d/$domain.conf"
    mkdir -p "$index_dir" "$conf_d" "$OP_OPENRESTY_CONF/certs/$domain" 2>/dev/null ||
        die "无法写入 $OP_WWWROOT，请确认 1Panel 的安装目录是否为 $OP_BASE。"
    write_disguise_page "$index_dir"
    chmod -R 755 "$site_dir" 2>/dev/null || true
    cert_deliver "$domain" "$OP_OPENRESTY_CONF/certs/$domain/fullchain.pem" "$OP_OPENRESTY_CONF/certs/$domain/privkey.pem"
    [ -f "$conf" ] && cp -a "$conf" "$conf.v2bx-bak.$(date +%Y%m%d%H%M%S)"
    [ "$transport" = ws ] && proxy_block=$(proxy_locations "$int_port" $(all_proxy_paths))
    {
        cat <<EOF
# 由 v2bx-caddy-enhanced 生成
server {
    listen 80;
    server_name ${domain};
    return 301 https://\$host:${ext_port}\$request_uri;
}

server {
    listen ${ext_port} ssl;
    http2 on;
    server_name ${domain};

    ssl_certificate /usr/local/openresty/nginx/conf/certs/${domain}/fullchain.pem;
    ssl_certificate_key /usr/local/openresty/nginx/conf/certs/${domain}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384;
    ssl_prefer_server_ciphers off;
    ssl_session_cache shared:SSL:10m;
    ssl_session_tickets off;

    root /www/sites/${domain}/index;
    index index.html;
    server_tokens off;

${proxy_block}

    location / {
        try_files \$uri \$uri/ /index.html;
    }

    location ~ /\\. {
        deny all;
    }
}
EOF
    } >"$conf"
    if ! op_test_config >/dev/null 2>&1; then
        op_test_config 2>&1 | tail -n 6 >&2
        rm -f "$conf"
        die 'OpenResty 配置校验失败，已移除新生成的站点配置。'
    fi
    op_reload || die 'OpenResty 重载失败。'
    # 1Panel 防火墙
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
        ufw allow "${ext_port}/tcp" >/dev/null 2>&1 || true
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd --permanent --add-port="${ext_port}/tcp" >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1 || true
    fi
    if [ "$transport" = tcp ]; then
        info "1Panel 站点已生效：https://${domain}:${ext_port}（伪装页；V2bX 在 ${int_port} 直接提供 TLS）"
    else
        info "1Panel 站点已生效：https://${domain}:${ext_port} → 127.0.0.1:${int_port}"
    fi
}
