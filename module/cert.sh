#!/bin/bash
# v2bx-caddy-enhanced 证书模块：用 acme.sh 为伪装域名签发证书，交付给 V2bX、Caddy 或面板站点。
# 本文件只被入口脚本 source，不会单独执行。

ACME_HOME=/root/.acme.sh
ACME_SH="$ACME_HOME/acme.sh"
CERT_HOME=/etc/v2bx-caddy/certs
STATE_DIR=/etc/v2bx-caddy
CERT_PROVIDER=''
RELOAD_HOOK="$STATE_DIR/reload.sh"

ACME_ACCOUNT_EMAIL=''   # 安装 acme.sh 时用的账号邮箱；为空则不传，acme.sh 会自动生成

acme_available() { [ -x "$ACME_SH" ] || command -v acme.sh >/dev/null 2>&1; }

acme() { if [ -x "$ACME_SH" ]; then "$ACME_SH" "$@"; else command acme.sh "$@"; fi; }

install_acme() {
    local email_args=()
    acme_available && return 0
    info '安装 acme.sh（证书工具）...'
    curl -fsSL --connect-timeout 15 --max-time 180 https://get.acme.sh -o /tmp/v2bx-acme-install.sh ||
        { rm -f /tmp/v2bx-acme-install.sh; return 1; }
    # 用域名拼一个账号邮箱；Let's Encrypt 不接受 example.com 这类占位地址
    [ -n "$ACME_ACCOUNT_EMAIL" ] && email_args=(email="$ACME_ACCOUNT_EMAIL")
    sh /tmp/v2bx-acme-install.sh ${email_args[@]+"${email_args[@]}"} >/dev/null 2>&1
    rm -f /tmp/v2bx-acme-install.sh
    acme_available
}

# 证书和私钥都存在，且 30 天内不会过期
cert_files_valid() {
    [ -s "$1" ] && [ -s "$2" ] &&
        openssl x509 -in "$1" -noout -checkend $((30 * 86400)) >/dev/null 2>&1
}

cert_matches_domain() {  # 证书文件 域名
    [ -s "$1" ] && openssl x509 -in "$1" -noout -subject 2>/dev/null | grep -qi "CN *= *$2"
}

acme_dns_env_names() {
    case $1 in
        ali)          echo 'Ali_Key Ali_Secret' ;;
        cloudflare)   echo 'CF_Token' ;;
        dnspod)       echo 'DP_Id DP_Key' ;;
        gdnspod)      echo 'GD_Key GD_Secret' ;;
        godaddy)      echo 'GD_Key GD_Secret' ;;
        namecheap)    echo 'Namecheap_User Namecheap_Api' ;;
        porkbun)      echo 'Porkbun_Key Porkbun_Secret' ;;
        cloudns)      echo 'CyEmail CySubdomain CyPat' ;;
        he)           echo 'HE_Username HE_Password' ;;
        duckdns)      echo 'DuckDNS_Token' ;;
        linode)       echo 'Linode_V4_API_Key' ;;
        digitalocean) echo 'DO_API_KEY' ;;
        vultr)        echo 'VULTR_API_KEY' ;;
        hetzner)      echo 'HETZNER_API_KEY' ;;
        ovh)          echo 'OVH_AK OVH_AS OVH_END_POINT' ;;
        gandi)        echo 'GANDI_LIVEDNS_KEY' ;;
        scaleway)     echo 'SCALEWAY_API_TOKEN' ;;
        aws)          echo 'AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY' ;;
        *)            echo '' ;;
    esac
}

# 每个凭据的获取说明，向导提问时展示
acme_dns_env_help() {
    case $1 in
        CF_Token)
            echo 'Cloudflare API Token：登录 dash.cloudflare.com → 右下角 My Profile → API Tokens → Create Token'
            echo '  → 选 "Edit zone DNS" 模板 → Zone Resources 选 All zones（或指定 lilizy.com）→ Continue → Create'
            echo '  → 复制生成的 Token（只显示一次）。只需要这一个，不用 Account ID。' ;;
        Ali_Key)      echo '阿里云 AccessKey ID：ram.console.aliyun.com → 创建 AccessKey（需 AliyunDNSFullAccess 权限）' ;;
        Ali_Secret)   echo '阿里云 AccessKey Secret' ;;
        DP_Id)        echo 'DNSPod（腾讯云）ID：console.dnspod.cn → 用户中心 → API 密钥 → DNSPod Token → ID' ;;
        DP_Key)       echo 'DNSpod Token 的 Key（与上面的 ID 配对）' ;;
        GD_Key)       echo 'GoDaddy API Key：developer.godaddy.com → Keys → Create New API Key（Production）' ;;
        GD_Secret)    echo 'GoDaddy API Secret' ;;
        Namecheap_User) echo 'Namecheap 用户名：ap.www.namecheap.com → Profile → Tools → API Access → 开启 API' ;;
        Namecheap_Api)  echo 'Namecheap API Key（同一页面，需加白名单服务器 IP）' ;;
        AWS_ACCESS_KEY_ID)     echo 'AWS Access Key ID（需 AmazonRoute53FullAccess）' ;;
        AWS_SECRET_ACCESS_KEY) echo 'AWS Secret Access Key' ;;
        *)            echo '' ;;
    esac
}

acme_dns_option() {
    case $1 in
        ali)          echo '--dns dns_ali' ;;
        cloudflare)   echo '--dns dns_cf' ;;
        dnspod)       echo '--dns dns_dp' ;;
        gdnspod)      echo '--dns dns_gd' ;;
        godaddy)      echo '--dns dns_gd' ;;
        namecheap)    echo '--dns dns_namecheap' ;;
        porkbun)      echo '--dns dns_porkbun' ;;
        cloudns)      echo '--dns dns_cloudns' ;;
        he)           echo '--dns dns_he' ;;
        duckdns)      echo '--dns dns_duckdns' ;;
        linode)       echo '--dns dns_linode_v4' ;;
        digitalocean) echo '--dns dns_dgon' ;;
        vultr)        echo '--dns dns_vultr' ;;
        hetzner)      echo '--dns dns_hetzner' ;;
        ovh)          echo '--dns dns_ovh' ;;
        gandi)        echo '--dns dns_gandi_livedns' ;;
        scaleway)     echo '--dns dns_scaleway' ;;
        aws)          echo '--dns dns_aws' ;;
        *)            echo '' ;;
    esac
}

acme_issue_http() {  # 域名 base
    local domain=$1 base=$2 rc=0
    acme --issue --server letsencrypt -d "$domain" -w "$base/challenge" \
        --keylength ec-384 --cert-file "$base/cert.pem" --key-file "$base/privkey.pem" \
        --fullchain-file "$base/fullchain.pem" --log "$base/acme.log" || rc=$?
    [ $rc -eq 0 ] || { tail -n 12 "$base/acme.log" >&2 2>/dev/null || true; return 1; }
}

acme_issue_dns() {  # 域名 provider base
    local domain=$1 provider=$2 base=$3 rc=0 name
    for name in $(acme_dns_env_names "$provider"); do
        [ -n "${!name:-}" ] || { warn "缺少环境变量 $name。"; return 1; }
    done
    acme --issue --server letsencrypt -d "$domain" $(acme_dns_option "$provider") \
        --keylength ec-384 --cert-file "$base/cert.pem" --key-file "$base/privkey.pem" \
        --fullchain-file "$base/fullchain.pem" --log "$base/acme.log" || rc=$?
    [ $rc -eq 0 ] || { tail -n 12 "$base/acme.log" >&2 2>/dev/null || true; return 1; }
}

# 把 fullchain/privkey 复制到目标位置，权限 600；内容没变就不动
copy_cert_pair() {  # 源目录 目标证书 目标私钥
    local src=$1 out_cert=$2 out_key=$3
    [ -s "$src/fullchain.pem" ] && [ -s "$src/privkey.pem" ] || return 1
    if cmp -s "$src/fullchain.pem" "$out_cert" 2>/dev/null &&
       cmp -s "$src/privkey.pem" "$out_key" 2>/dev/null; then
        return 0
    fi
    mkdir -p "$(dirname "$out_cert")" "$(dirname "$out_key")" || return 1
    cp -f "$src/fullchain.pem" "$out_cert" && cp -f "$src/privkey.pem" "$out_key" || return 1
    chmod 600 "$out_cert" "$out_key"
    CHANGED=1
}

# 读取 /etc/v2bx-caddy/targets 里的证书交付目标
# 每行：v2bx | caddy | 面板站点域名 | 证书路径 | 私钥路径
cert_targets() { [ -f "$STATE_DIR/targets" ] && cat "$STATE_DIR/targets"; return 0; }

add_cert_target() {  # 类型 证书路径 私钥路径
    mkdir -p "$STATE_DIR"
    touch "$STATE_DIR/targets"
    if awk -F'|' -v c="$2" '$2 == c' "$STATE_DIR/targets" | grep -q .; then
        return 0
    fi
    printf '%s|%s|%s\n' "$1" "$2" "$3" >>"$STATE_DIR/targets"
}

# 续期/变更后的重载钩子：把证书同步到所有已登记目标，再重载对应服务
write_reload_hook() {
    mkdir -p "$STATE_DIR"
    cat >"$RELOAD_HOOK" <<'HOOK'
#!/bin/bash
# 证书续期钩子：由 acme.sh --reloadcmd 调用，也可手动执行。
# 同步 fullchain/privkey 到 targets 里登记的所有位置，再重载服务。
set -u
DOMAIN=${Le_Domain:-}
SRC="/etc/v2bx-caddy/certs/$DOMAIN"
TARGETS=/etc/v2bx-caddy/targets
[ -n "$DOMAIN" ] && [ -s "$SRC/fullchain.pem" ] && [ -s "$SRC/privkey.pem" ] || {
    echo "reload-hook: 域名或证书缺失 ($DOMAIN)" >&2; exit 1; }
CHANGED=0
while IFS='|' read -r kind cert key; do
    [ -n "$cert" ] || continue
    mkdir -p "$(dirname "$cert")" "$(dirname "$key")" 2>/dev/null
    if cmp -s "$SRC/fullchain.pem" "$cert" 2>/dev/null && cmp -s "$SRC/privkey.pem" "$key" 2>/dev/null; then
        continue
    fi
    cp -f "$SRC/fullchain.pem" "$cert" && cp -f "$SRC/privkey.pem" "$key" || {
        echo "reload-hook: 复制到 $cert 失败" >&2; continue; }
    chmod 600 "$cert" "$key"
    # 宝塔：站点私钥固定在 vhost/cert/<站点>/privkey.pem
    case $cert in
        /www/server/panel/vhost/cert/*) chown www:www "$cert" "$key" 2>/dev/null ;;
    esac
    echo "reload-hook: 已更新 $cert"
    CHANGED=1
done <"$TARGETS"
[ "$CHANGED" = 1 ] || { echo "reload-hook: 证书无变化"; exit 0; }
if systemctl is-active caddy >/dev/null 2>&1; then systemctl reload caddy; fi
if systemctl is-active nginx >/dev/null 2>&1; then systemctl reload nginx; fi
if systemctl is-active openresty >/dev/null 2>&1; then systemctl reload openresty; fi
if systemctl is-active V2bX >/dev/null 2>&1; then systemctl restart V2bX; fi
echo "reload-hook: 服务已重载"
HOOK
    chmod 700 "$RELOAD_HOOK"
}

# cert_install 域名 → 0
# 证书保存在 $CERT_HOME/<域名>/，并登记到 acme.sh 自动续期，续期后调用 reload 钩子。
cert_install() {
    local domain=$1 base="$CERT_HOME/$1" choice provider name src_cert src_key listener
    mkdir -p "$base" "$STATE_DIR"
    ACME_ACCOUNT_EMAIL="admin@${domain#*.}"   # 签发机构的账号邮箱，用域名拼，避免占位地址被拒
    install_acme || die '无法安装 acme.sh。请检查到 get.acme.sh 的网络，或手动安装 acme.sh 后重试。'
    write_reload_hook

    if cert_files_valid "$base/fullchain.pem" "$base/privkey.pem"; then
        info "检测到 $domain 的可用证书，直接使用。"
        return 0
    fi

    while :; do
        step '--- 选择证书获取方式 ---'
        echo '  1. DNS 验证（推荐：不需要 80 端口；需要域名 DNS 服务商的 API 凭据）'
        echo '  2. HTTP 验证（需要本机 80 端口空闲且能被公网访问）'
        echo '  3. 使用已有证书（PEM 证书 + 私钥）'
        wiz_ask choice '请选择 [1-3]' 1
        case $choice in
            1)
                wiz_ask provider 'DNS 服务商（ali/cloudflare/dnspod/godaddy/namecheap/…）' cloudflare
                provider=${provider// /}
                if [ -z "$(acme_dns_env_names "$provider")" ]; then
                    warn '暂不支持该服务商，请换一个或改用其他方式。'; continue
                fi
                for name in $(acme_dns_env_names "$provider"); do
                    help=$(acme_dns_env_help "$name")
                    [ -n "$help" ] && printf '%s\n' "$help"
                    while :; do
                        wiz_ask_secret "$name" "请输入 $name"
                        [ -n "${!name}" ] && break
                        warn "$name 不能为空。"
                    done
                done
                info "正在通过 $provider 做 DNS 验证，通常需要 1-3 分钟..."
                if ! acme_issue_dns "$domain" "$provider" "$base"; then
                    warn "DNS 验证签发失败。请核对 $provider 的凭据和权限（Token 需有 DNS 编辑权限、域名在该账号下），或换一种方式。"
                    continue
                fi
                CERT_PROVIDER=$provider
                ;;
            2)
                listener=$(port_listener 80)
                if [ -n "$listener" ]; then
                    warn "本机 80 端口正被 $listener 占用，HTTP 验证会失败。请选 DNS 验证或使用已有证书。"
                    continue
                fi
                info '正在通过 HTTP-01 验证签发...'
                if ! acme_issue_http "$domain" "$base"; then
                    warn 'HTTP 验证签发失败。请确认域名已解析到本机、80 端口已放行；也可换 DNS 验证。'; continue
                fi
                ;;
            3)
                wiz_ask src_cert '证书文件路径（fullchain.pem）' ''
                wiz_ask src_key '私钥文件路径（privkey.pem）' ''
                if ! cert_matches_domain "$src_cert" "$domain"; then
                    warn "证书不存在或与 $domain 不匹配。"; continue
                fi
                if ! openssl pkey -in "$src_key" -noout >/dev/null 2>&1; then
                    warn '私钥文件不存在或不是合法的 PEM 私钥。'; continue
                fi
                cp -f "$src_cert" "$base/fullchain.pem" && cp -f "$src_key" "$base/privkey.pem" ||
                    { warn '复制证书失败。'; continue; }
                chmod 600 "$base/"*.pem
                info '已导入现有证书。'
                ;;
            *) warn '请输入 1、2 或 3。'; continue ;;
        esac
        cert_files_valid "$base/fullchain.pem" "$base/privkey.pem" && break
        warn '没有拿到可用证书，请重新选择。'
    done

    # DNS 验证的凭据写入 acme.sh 配置，续期时才能继续通过 DNS 验证
    if [ -n "$CERT_PROVIDER" ]; then
        umask 077
        {
            echo "CERT_PROVIDER=$CERT_PROVIDER"
            for name in $(acme_dns_env_names "$CERT_PROVIDER"); do
                printf '%s=%q\n' "$name" "${!name}"
            done
        } >"$STATE_DIR/acme-dns.conf"
        umask 022
        info 'DNS 凭据已保存到 /etc/v2bx-caddy/acme-dns.conf（仅 root 可读）。'
    fi

    if ! acme --install-cert -d "$domain" --ecc \
        --cert-file "$base/cert.pem" --key-file "$base/privkey.pem" \
        --fullchain-file "$base/fullchain.pem" --reloadcmd "$RELOAD_HOOK" >/dev/null 2>&1; then
        warn '注册自动续期失败：证书可用，但到期前需要手动续期。'
    else
        info '已登记自动续期，续期后会自动同步到 V2bX / Caddy / 面板站点。'
    fi
    return 0
}

# cert_deliver 证书路径 私钥路径：把当前证书复制过去并登记为续期目标
cert_deliver() {
    local domain=$1 out_cert=$2 out_key=$3
    copy_cert_pair "$CERT_HOME/$domain" "$out_cert" "$out_key" || die "交付证书到 $out_cert 失败。"
    add_cert_target "$domain" "$out_cert" "$out_key"
    chmod 600 "$out_cert" "$out_key"
}
