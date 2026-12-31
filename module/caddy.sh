#!/bin/bash
# v2bx-caddy-enhanced Caddy 后端：服务器没有 Web 面板、80/443 空闲时使用。
# Caddy 在对外端口做 TLS 终止，VMess 路径反代到 V2bX，其余请求返回伪装页。
# 本文件只被入口脚本 source，不会单独执行。

CADDY_BIN=/usr/local/bin/caddy
CADDY_VERSION=2.10.0
CADDYFILE=/etc/caddy/Caddyfile
CADDY_WEB_ROOT=/var/www/v2bx-disguise
CADDY_TLS_DIR=/etc/caddy/tls

caddy_available() { [ -x "$CADDY_BIN" ] && "$CADDY_BIN" version >/dev/null 2>&1; }

caddy_install() {
    local arch tag url tmp
    caddy_available && { info "Caddy 已安装：$("$CADDY_BIN" version | awk '{print $1}')"; return 0; }
    arch=$(uname -m)
    case $arch in
        x86_64|amd64) tag=linux_amd64 ;;
        aarch64|arm64) tag=linux_arm64 ;;
        *) die "Caddy 不支持架构 $arch。" ;;
    esac
    url="https://github.com/caddyserver/caddy/releases/download/v${CADDY_VERSION}/caddy_${CADDY_VERSION}_${tag}.tar.gz"
    info "下载 Caddy $CADDY_VERSION..."
    tmp=$(mktemp -d) || return 1
    curl -fsSL --connect-timeout 15 --max-time 300 "$url" -o "$tmp/caddy.tar.gz" || {
        rm -rf "$tmp"; warn '下载 Caddy 失败。'; return 1; }
    tar -xzf "$tmp/caddy.tar.gz" -C "$tmp" || { rm -rf "$tmp"; return 1; }
    install -m 0755 "$tmp/caddy" "$CADDY_BIN" || { rm -rf "$tmp"; return 1; }
    rm -rf "$tmp"
    caddy_available || return 1
    info 'Caddy 安装完成。'
}

caddy_write_systemd() {
    cat >/etc/systemd/system/caddy.service <<'UNIT'
[Unit]
Description=Caddy (V2bX disguise site)
After=network.target V2bX.service
Wants=V2bX.service

[Service]
Type=exec
User=root
ExecStart=/usr/local/bin/caddy run --config /etc/caddy/Caddyfile --adapter caddyfile
Restart=always
RestartSec=5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
}

# caddy_generate 域名 站点端口 内部端口 传输模式 [额外反代路径，空格分隔]
# transport=tcp：只放伪装页，不反代（V2bX 自己在另一个端口做 TLS）
# transport=ws ：伪装页 + 按路径反代到 V2bX
caddy_generate() {
    local domain=$1 ext_port=$2 int_port=$3 transport=${4:-ws} extra_paths=${5:-} matcher proxy_block=''
    if [ "$transport" = ws ]; then
        matcher='/ws* /xray* /vless* /vmess* /trojan* /hysteria* /grpc*'
        [ -n "$extra_paths" ] && matcher="$matcher $extra_paths"
        proxy_block="	# 代理协议路径 → V2bX
	@proxy path ${matcher}
	reverse_proxy @proxy 127.0.0.1:${int_port}"
    fi
    mkdir -p "$CADDY_TLS_DIR" "$CADDY_WEB_ROOT"
    write_disguise_page "$CADDY_WEB_ROOT"
    cat >"$CADDYFILE" <<EOF
# 由 v2bx-caddy-enhanced 生成。手动修改前先备份。
{
	admin off
	auto_https off
}

${domain}:${ext_port} {
	tls ${CADDY_TLS_DIR}/${domain}.crt ${CADDY_TLS_DIR}/${domain}.key

${proxy_block}

	# 其余请求 → 伪装页
	root * ${CADDY_WEB_ROOT}
	try_files {path} /index.html
	file_server

	header Server nginx
	encode gzip
}
EOF
    "$CADDY_BIN" validate --config "$CADDYFILE" --adapter caddyfile >/dev/null 2>&1 ||
        { "$CADDY_BIN" validate --config "$CADDYFILE" --adapter caddyfile 2>&1 | tail -n 8 >&2; return 1; }
}

caddy_apply() {
    systemctl enable caddy >/dev/null 2>&1
    systemctl restart caddy
    sleep 3
    systemctl is-active caddy >/dev/null 2>&1
}

caddy_show_logs() { journalctl -u caddy -n 20 --no-pager >&2; }

# caddy_setup 域名 对外端口 内部端口 → 0
caddy_setup() {
    local domain=$1 ext_port=$2 int_port=$3 transport=${4:-ws}
    step '--- 配置 Caddy 伪装站 ---'
    caddy_install || die 'Caddy 安装失败。'
    caddy_write_systemd
    mkdir -p "$CADDY_TLS_DIR"
    cert_deliver "$domain" "$CADDY_TLS_DIR/$domain.crt" "$CADDY_TLS_DIR/$domain.key"
    caddy_generate "$domain" "$ext_port" "$int_port" "$transport" "${EXTRA_PROXY_PATHS:-}" ||
        die 'Caddyfile 校验失败。'
    if ! caddy_apply; then
        caddy_show_logs
        die 'Caddy 启动失败。常见原因：对外端口被占用、证书与私钥不匹配。'
    fi
    if [ "$transport" = tcp ]; then
        info "Caddy 已启动：https://${domain}:${ext_port}（伪装页；V2bX 在 ${int_port} 直接提供 TLS）"
    else
        info "Caddy 已启动：https://${domain}:${ext_port} → 127.0.0.1:${int_port}"
    fi
}
