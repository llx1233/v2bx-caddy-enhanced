#!/bin/bash
# ============================================================
# V2bX 伪装站 (Caddy Reverse Proxy) 一键部署模块 v1.1
# 修复：管道/非交互模式下的 read 对齐问题
# ============================================================

red='\033[0;31m'
green='\033[0;32m'
yellow='\033[0;33m'
plain='\033[0m'

CADDY_BIN="/usr/local/bin/caddy"
CADDY_VERSION="v2.10.0"
FALLBACK_TITLE="Network Service"
FALLBACK_DESC="This endpoint is currently under maintenance. Please try again later."

# Helper: safe read that works in both interactive and piped modes
safe_read() {
    local prompt="$1" var_name="$2" default="${3:-}"
    # In pipe mode, echo the prompt to stderr so user sees it, read from stdin
    if [ ! -t 0 ]; then
        # Non-interactive: just consume one line silently
        read -r "$var_name" || true
        [ -z "$$var_name" ] && eval "$var_name='$default'"
    else
        # Interactive: show prompt and wait
        eval "read -rp '$prompt' $var_name"
        [ -z "$$var_name" ] && eval "$var_name='$default'"
    fi
}

check_caddy_installed() {
    if [ -f "$CADDY_BIN" ] && $CADDY_BIN version >/dev/null 2>&1; then
        echo -e "${green}检测到 Caddy: $($CADDY_BIN version 2>&1 | head -1)${plain}"
        return 0
    fi
    return 1
}

install_caddy() {
    echo -e "${yellow}下载 Caddy ${CADDY_VERSION}...${plain}"
    ARCH=$(uname -m)
    case "$ARCH" in
        x86_64|amd64) ARCH_TAG="linux_amd64" ;;
        aarch64|arm64) ARCH_TAG="linux_arm64" ;;
        *) echo -e "${red}不支持架构: $ARCH${plain}"; return 1 ;;
    esac
    URL="https://github.com/caddyserver/caddy/releases/download/${CADDY_VERSION}/caddy_${CADDY_VERSION}_${ARCH_TAG}.tar.gz"
    mkdir -p /tmp/_c && cd /tmp/_c
    curl -fsSL --max-time 180 "$URL" -o c.tgz && tar -xzf c.tgz && rm -f c.tgz && chmod +x "$CADDY_BIN" || { echo -e "${red}下载失败${plain}"; return 1; }
    cd / && rm -rf /tmp/_c; echo -e "${green}Caddy 安装完成${plain}"; return 0
}

generate_fallback_page() {
    mkdir -p /var/www/html
    cat > /var/www/html/index.html << HTMLEOF
<!DOCTYPE html>
<html lang="en">
<head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>$FALLBACK_TITLE</title>
<style>body{font-family:system-ui,-apple-system,sans-serif;margin:0;padding:60px 20px;background:#f7f7f7;color:#333}h1{font-size:24px}p{line-height:1.7;font-size:15px;color:#555}.meta{color:#999;font-size:13px;margin-top:48px;border-top:1px solid #ddd;padding-top:16px}</style></head>
<body><h1>$FALLBACK_TITLE</h1><p>$FALLBACK_DESC</p><div class="meta">Node status: operational</div></body></html>
HTMLEOF
    chown -R nobody:nogroup /var/www/html 2>/dev/null || true
}

generate_caddyfile() {
    local D="$1" EP="${2:-8443}" IP="${3:-80}" CF="$4" KF="$5"
    cat > /etc/caddy/Caddyfile << CEOF
{
    admin off
    auto_https off
}

${D}:${EP} {
    tls ${CF} ${KF}

    @vmesspath path /ws* /xray* /vless* /trojan* /hysteria*
    reverse_proxy @vmesspath http://127.0.0.1:${IP}

    root * /var/www/html
    file_server

    header Server "nginx"
}
CEOF
    echo -e "${green}Caddyfile 已生成${plain}"
}

create_systemd_unit() {
    cat > /etc/systemd/system/caddy.service << 'UEOF'
[Unit]
Description=Caddy Reverse Proxy (VMess Disguise)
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
UEOF
    systemctl daemon-reload
}

start_caddy() {
    echo -e "${yellow}验证配置...${plain}"
    $CADDY_BIN validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 || { echo -e "${red}Caddyfile 无效${plain}"; return 1; }
    systemctl enable caddy >/dev/null 2>&1
    systemctl start caddy
    sleep 4
    systemctl is-active caddy >/dev/null 2>&1 && { echo -e "${green}Caddy 已启动${plain}"; return 0; } || { echo -e "${red}Caddy 启动失败${plain}"; return 1; }
}

setup_caddy_disguise() {
    echo ""; echo -e "${green}=== Caddy 伪装站部署 ===${plain}"
    check_caddy_installed || install_caddy || return 1
    
    safe_read "节点域名" DOMAIN ""
    [ -z "$DOMAIN" ] && { echo -e "${red}域名为空${plain}"; return 1; }
    
    safe_read "证书路径" CERT_FILE "/etc/V2bX/fullchain.cer"
    safe_read "私钥路径" KEY_FILE "/etc/V2bX/cert.key"
    
    if [ ! -f "$CERT_FILE" ]; then
        echo -e "${yellow}⚠️ 证书不存在，继续配置后V2bX签发即生效${plain}"
    fi
    
    safe_read "对外端口" EXTERNAL_PORT "8443"
    
    V2BX_PORT=$(ss -tlnp | grep V2bX | grep -oE ':[0-9]+' | tr -d ':' | head -1)
    INTERNAL_PORT="${V2BX_PORT:-80}"
    echo -e "${green}V2bX 内部端口: $INTERNAL_PORT${plain}"
    
    echo ""; echo "--- 确认 ---"; echo "  域名=$DOMAIN 外部=$EXTERNAL_PORT 内部=$INTERNAL_PORT"
    safe_read "确认(y/n)" CONFIRM "y"
    [[ ! "$CONFIRM" =~ ^[Yy] ]] && { echo "已取消"; return 1; }
    
    generate_fallback_page
    generate_caddyfile "$DOMAIN" "$EXTERNAL_PORT" "$INTERNAL_PORT" "$CERT_FILE" "$KEY_FILE"
    create_systemd_unit
    start_caddy || return 1
    
    sleep 2
    local HC=$(curl -sk --max-time 8 -o /dev/null -w '%{http_code}' "https://${DOMAIN}:${EXTERNAL_PORT}/" 2>/dev/null)
    echo ""; echo "验证: HTTP $HC | https://${DOMAIN}:${EXTERNAL_PORT}"
}
