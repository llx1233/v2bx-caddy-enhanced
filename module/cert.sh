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

# Let's Encrypt 拒绝注册的占位邮箱域名（ reserved / example TLDs ）
acme_email_is_placeholder() {
    case ${1,,} in
        *@example.com|*@example.net|*@example.org|*@example|*@test|*@invalid|*@localhost|*@xxx|*@domain.com)
            return 0 ;;
        *)  return 1 ;;
    esac
}

# 已安装的 acme.sh 会把账号邮箱持久化到 account.conf。如果早期版本写入了占位邮箱，
# 签发时会在 "Registering account" 阶段被 Let's Encrypt 拒绝（forbidden domain）。
# 这里把它替换成基于真实域名的地址，并让 acme.sh 重新注册。
acme_fix_account_email() {
    local conf="$ACME_HOME/account.conf" current
    [ -f "$conf" ] || return 0
    current=$(sed -n "s/^ACCOUNT_EMAIL='\(.*\)'$/\1/p" "$conf" 2>/dev/null | head -n1)
    acme_email_is_placeholder "$current" || return 0
    [ -n "$ACME_ACCOUNT_EMAIL" ] || return 0
    info "acme.sh 的账号邮箱是占位地址（$current），改为 $ACME_ACCOUNT_EMAIL 并重新注册..."
    cp -a "$conf" "$conf.v2bx-bak.$(date +%Y%m%d%H%M%S)"
    sed -i "s|^ACCOUNT_EMAIL=.*|ACCOUNT_EMAIL='$ACME_ACCOUNT_EMAIL'|" "$conf"
    # 删掉旧账号密钥，让 acme.sh 用新邮箱重新注册
    rm -f "$ACME_HOME/ca/acme-v02.api.letsencrypt.org/directory/account.key" 2>/dev/null
    grep -q "^ACCOUNT_EMAIL='$ACME_ACCOUNT_EMAIL'" "$conf"
}

acme_dns_hook_file() {  # 服务商 → 插件文件名（如 cloudflare → dns_cf.sh）
    local opt
    opt=$(acme_dns_option "$1" 2>/dev/null)
    echo "${opt#--dns }.sh"
    return 0
}

# 单文件安装只包含主脚本，DNS 插件要按服务商单独下载——没有它 DNS-01 会退回
# 「手动加 TXT」模式（用户看到的就是 Cannot find DNS API hook for: dns_cf）。
# 插件随主脚本一起常驻 $ACME_HOME/dnsapi/，续期 cron 也靠它。
acme_fetch_dns_hook() {  # 服务商（空 = 不需要）
    local provider=$1 file out url size
    [ -n "$provider" ] || return 0
    file=$(acme_dns_hook_file "$provider")
    [ -n "$file" ] || return 0
    if [ -s "$ACME_HOME/dnsapi/$file" ]; then
        info "DNS 插件已存在：$ACME_HOME/dnsapi/$file"
        return 0
    fi
    mkdir -p "$ACME_HOME/dnsapi" || return 1
    for url in \
        "https://cdn.jsdelivr.net/gh/acmesh-official/acme.sh@master/dnsapi/$file" \
        "https://gitee.com/neilpang/acme.sh/raw/master/dnsapi/$file" \
        "https://raw.githubusercontent.com/acmesh-official/acme.sh/master/dnsapi/$file"; do
        info "下载 DNS 插件 $file：$url"
        out="$ACME_HOME/dnsapi/$file.tmp"
        rm -f "$out"
        if curl -fsSL --connect-timeout 15 --max-time 120 "$url" -o "$out" 2>/dev/null &&
           { size=$(wc -c <"$out" 2>/dev/null || echo 0); [ "${size:-0}" -gt 1000 ]; } &&
           head -n 1 "$out" 2>/dev/null | grep -q '^#!' &&
           bash -n "$out" 2>/dev/null; then
            mv -f "$out" "${out%.tmp}"
            info "DNS 插件已就位：${out%.tmp}"
            return 0
        fi
        warn "该源不可用。"
    done
    rm -f "$out" 2>/dev/null || true
    warn "所有镜像都取不到 $file。DNS 验证将退回「手动加 TXT」模式。"
    return 1
}

# 直接下载 acme.sh 单文件（不经过安装脚本）。acme.sh 本身就是单个 bash 脚本，
# 放到 $ACME_HOME/acme.sh 即可用；jsdelivr / gitee 在国内网络也通，gitee 是官方镜像。
acme_install_via_single_file() {
    local provider="$1" url out="$ACME_HOME/acme.sh" size
    mkdir -p "$ACME_HOME" || { warn "无法创建 $ACME_HOME。"; return 1; }
    for url in \
        "https://cdn.jsdelivr.net/gh/acmesh-official/acme.sh@master/acme.sh" \
        "https://gitee.com/neilpang/acme.sh/raw/master/acme.sh" \
        "https://raw.githubusercontent.com/acmesh-official/acme.sh/master/acme.sh"; do
        info "尝试直接下载 acme.sh：$url"
        rm -f "$out.tmp"
        if curl -fsSL --connect-timeout 15 --max-time 240 "$url" -o "$out.tmp" 2>/dev/null &&
           { size=$(wc -c <"$out.tmp" 2>/dev/null || echo 0); [ "${size:-0}" -gt 100000 ]; } &&
           head -n 1 "$out.tmp" 2>/dev/null | grep -q '^#!' &&
           bash -n "$out.tmp" 2>/dev/null; then
            mv -f "$out.tmp" "$out"
            chmod +x "$out"
            info "acme.sh 已就位：$out"
            # 不依赖 acme.sh 自带安装器的续期：直接写 cron
            cat >/etc/cron.d/v2bx-acme-renew <<CRON
# 由 v2bx-caddy-enhanced 管理：acme.sh 续期（证书更新后经 reload 钩子同步）
23 3 * * * root $out --cron --home "$ACME_HOME" >/dev/null 2>&1
CRON
            chmod 644 /etc/cron.d/v2bx-acme-renew
            return 0
        fi
        warn "该源不可用或内容无效。"
    done
    rm -f "$out.tmp"
    return 1
}

install_acme() {  # 可选参数：DNS 服务商（决定要不要下载对应插件）
    local provider="${1:-}" tmp
    if acme_available; then
        acme_fix_account_email
        acme_fetch_dns_hook "$provider"
        return 0
    fi
    info '安装 acme.sh（证书工具）...'
    tmp=$(mktemp -d 2>/dev/null) || tmp=$(mktemp -d -p "$STATE_DIR" 2>/dev/null)
    if [ -z "$tmp" ]; then
        warn '创建临时目录失败（磁盘满了？）：'
        df -h /tmp /root 2>/dev/null | sed 's/^/  /' >&2
        return 1
    fi
    # 源 1：get.acme.sh 官方安装脚本
    if curl -fsSL --connect-timeout 15 --max-time 180 https://get.acme.sh -o "$tmp/get.sh" 2>"$tmp/err1"; then
        # 用域名拼一个账号邮箱；Let's Encrypt 不接受 example.com 这类占位地址
        if sh "$tmp/get.sh" ${ACME_ACCOUNT_EMAIL:+email="$ACME_ACCOUNT_EMAIL"} >"$tmp/log1" 2>&1 &&
           acme_available; then
            rm -rf "$tmp"
            acme_fix_account_email
            acme_fetch_dns_hook "$provider"
            return 0
        fi
        warn 'get.acme.sh 安装未成功，安装脚本末尾输出：'
        tail -n 8 "$tmp/log1" >&2 2>/dev/null || true
        tail -n 2 "$tmp/err1" >&2 2>/dev/null || true
    else
        warn 'get.acme.sh 下载失败：'
        tail -n 2 "$tmp/err1" >&2 2>/dev/null || true
    fi
    # 源 2：GitHub tarball（get.acme.sh 本质也是从 GitHub 拉，但走的域名不同，可能一个通一个不通）
    info '改用 GitHub tarball 安装 acme.sh...'
    if curl -fsSL --connect-timeout 15 --max-time 300 \
            https://codeload.github.com/acmesh-official/acme.sh/tar.gz/refs/heads/master \
            -o "$tmp/acme.tgz" 2>"$tmp/err2"; then
        if tar -xzf "$tmp/acme.tgz" -C "$tmp" 2>/dev/null &&
           ( cd "$tmp"/acme.sh-master &&
             ./acme.sh --install --home "$ACME_HOME" \
                 ${ACME_ACCOUNT_EMAIL:+--accountemail "$ACME_ACCOUNT_EMAIL"} ) >"$tmp/log2" 2>&1; then
            rm -rf "$tmp"
            acme_available || return 1
            acme_fix_account_email
            acme_fetch_dns_hook "$provider"
            return 0
        fi
        warn 'tarball 安装失败，末尾输出：'
        tail -n 5 "$tmp/log2" >&2 2>/dev/null || true
    else
        warn 'GitHub tarball 下载失败：'
        tail -n 2 "$tmp/err2" >&2 2>/dev/null || true
    fi
    rm -rf "$tmp"
    # 源 3-5：单文件直下（jsdelivr / gitee / raw），不依赖安装脚本和网络代理链
    info '改用镜像直接下载 acme.sh 单文件...'
    if acme_install_via_single_file "$provider" && acme_available; then
        acme_fix_account_email
        acme_fetch_dns_hook "$provider"
        return 0
    fi
    warn '所有安装源都不可用。连通性测试：'
    curl -sS --connect-timeout 8 --max-time 15 -o /dev/null \
        -w '  get.acme.sh → HTTP %{http_code}\n' https://get.acme.sh 2>&1 | tail -n 1 || true
    curl -sS --connect-timeout 8 --max-time 15 -o /dev/null \
        -w '  codeload.github.com → HTTP %{http_code}\n' \
        https://codeload.github.com/acmesh-official/acme.sh/tar.gz/refs/heads/master 2>&1 | tail -n 1 || true
    curl -sS --connect-timeout 8 --max-time 15 -o /dev/null \
        -w '  gitee.com → HTTP %{http_code}\n' \
        https://gitee.com/neilpang/acme.sh/raw/master/acme.sh 2>&1 | tail -n 1 || true
    df -h /tmp /root 2>/dev/null | sed 's/^/  /' >&2
    warn '如果只是想用已有证书，重新运行向导并选「使用已有证书」——那条路不需要 acme.sh。'
    return 1
}

# 证书和私钥都存在，且 30 天内不会过期
cert_files_valid() {
    [ -s "$1" ] && [ -s "$2" ] &&
        openssl x509 -in "$1" -noout -checkend $((30 * 86400)) >/dev/null 2>&1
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
    : >"$base/acme.log"
    acme --issue --server letsencrypt -d "$domain" -w "$base/challenge" \
        --keylength ec-384 ${ACME_ACCOUNT_EMAIL:+--accountemail "$ACME_ACCOUNT_EMAIL"} \
        --cert-file "$base/cert.pem" --key-file "$base/privkey.pem" \
        --fullchain-file "$base/fullchain.pem" --log "$base/acme.log" || rc=$?
    [ $rc -eq 0 ] || { tail -n 12 "$base/acme.log" >&2 2>/dev/null || true; return 1; }
}

acme_issue_dns() {  # 域名 provider base
    local domain=$1 provider=$2 base=$3 rc=0 name
    for name in $(acme_dns_env_names "$provider"); do
        [ -n "${!name:-}" ] || { warn "缺少凭据 $name。"; return 1; }
        # acme.sh 是独立进程，只认环境变量；wiz_ask 读进来的是普通 shell 变量，必须 export
        export "$name=${!name}"
    done
    : >"$base/acme.log"   # 每次签发只保留本次日志，诊断不会被历史错误干扰
    acme --issue --server letsencrypt -d "$domain" $(acme_dns_option "$provider") \
        --keylength ec-384 ${ACME_ACCOUNT_EMAIL:+--accountemail "$ACME_ACCOUNT_EMAIL"} \
        --cert-file "$base/cert.pem" --key-file "$base/privkey.pem" \
        --fullchain-file "$base/fullchain.pem" --log "$base/acme.log" || rc=$?
    [ $rc -eq 0 ] || { tail -n 12 "$base/acme.log" >&2 2>/dev/null || true; return 1; }
}

# 读 acme.log 里的关键字，给出对应的原因和处理办法。日志本身已经在签发函数里 tail 过了。
acme_explain_failure() {  # 日志路径 方式 域名
    local log=$1 mode=$2 domain=$3
    [ -s "$log" ] || { warn '签发失败，且没有生成日志。请换一种方式或稍后重试。'; return 0; }
    warn "签发失败。原因："
    # 最具体的先判：凭据根本没传到 acme.sh（环境变量为空）
    if grep -q "You didn't specify" "$log"; then
        warn "  • acme.sh 没有收到 $mode 的凭据（环境变量为空）。"
        warn "    请更新脚本后重试；若仍出现，把这段日志贴给维护者。"
    elif grep -q 'Cannot find DNS API hook\|TXT record manually\|Please add the TXT' "$log"; then
        warn "  • acme.sh 缺少 DNS 服务商插件（$mode），退回了「手动加 TXT」模式。"
        warn "    更新脚本后重试：新版本安装 acme.sh 时会连同对应插件一起下载。"
    # ---- 账号注册阶段（和 DNS 服务商无关）----
    elif grep -q 'Account registration error' "$log" && grep -q 'forbidden domain' "$log"; then
        warn "  • ACME 账号邮箱是占位地址，Let's Encrypt 拒绝注册。"
        warn "    重新运行向导会自动修正 /root/.acme.sh/account.conf 里的邮箱。"
    elif grep -q 'Account registration error' "$log"; then
        warn "  • 向 Let's Encrypt 注册账号失败（不是 DNS 服务商的问题）。"
        warn "    看上方 Account registration error 的 detail；常见是邮箱无效或网络不通。"
    elif grep -q 'rateLimit\|too many failed\|"status": 429' "$log"; then
        warn "  • 触发了 Let's Encrypt 的频率限制（之前失败次数太多）。"
        warn "    日志里有 retry after 时间，等过了那个时间再试；或先选「使用已有证书」。"
    # ---- DNS 服务商阶段 ----
    elif grep -qi 'invalid token\|unauthorized\|invalid_api_key\|authentication\|permission\|not authorized' "$log"; then
        warn "  • $mode 拒绝了请求：凭据无效或没有权限。"
        warn "    检查 Token 是否复制完整、是否有 Zone:DNS:Edit 权限、域名是否在该账号下。"
    elif grep -qi 'domain not found\|no zone\|zone.*not.*found\|unknown domain' "$log"; then
        warn "  • $mode 账号下找不到 $domain 所属的区域（Zone）。"
        warn "    确认 $domain 的 DNS 托管在 $mode，且 Token 的 Zone Resources 包含它。"
    elif grep -qi 'dns check failed\|propagat\|txt record.*not\|cannot verify' "$log"; then
        warn "  • TXT 记录没有在全球 DNS 生效，Let's Encrypt 验证不到。"
        warn "    通常是服务商同步慢；等几分钟重试，或检查域名的 NS 是否指向 $mode。"
    elif grep -qi 'error adding txt\|error adding.*record' "$log"; then
        warn "  • $mode 添加 TXT 记录失败。看上方紧邻的 Error 行，通常是凭据或权限问题。"
    # ---- HTTP 阶段（只在 HTTP 验证模式下判）----
    elif [ "$mode" = http ] && grep -qi 'http-01\|invalid response\|fetch error\|connection refused\|verify.*timeout' "$log"; then
        warn "  • HTTP-01 验证失败：Let's Encrypt 访问不到本机 80 端口。"
        warn "    确认域名解析到本机、云防火墙/安全组放行了 80、本机 80 没被别的进程占用。"
    else
        warn "  • 未识别的错误。完整日志：$log"
        warn "    把最后一条 [ERROR] 行贴出来即可定位。"
    fi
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
    write_reload_hook

    # 之前导入过外部证书（如宝塔签发的）：先从来源同步，面板续期后这里自动跟上
    if [ -s "$base/source" ]; then
        local src_cert src_key
        src_cert=$(sed -n 1p "$base/source"); src_key=$(sed -n 2p "$base/source")
        if [ -s "$src_cert" ] && [ -s "$src_key" ] &&
           { ! cmp -s "$src_cert" "$base/fullchain.pem" 2>/dev/null ||
             ! cmp -s "$src_key"   "$base/privkey.pem" 2>/dev/null; }; then
            if cert_matches_domain "$src_cert" "$domain"; then
                cp -f "$src_cert" "$base/fullchain.pem" && cp -f "$src_key" "$base/privkey.pem" &&
                    chmod 600 "$base/"*.pem && info '来源证书已更新，已同步最新版本。'
            else
                warn "来源证书 $src_cert 已不再覆盖 $domain，需要重新选择证书。"
                rm -f "$base/source" "$base/fullchain.pem" "$base/privkey.pem"
            fi
        fi
    fi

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
                # 先知道服务商，安装 acme.sh 时才能把对应的 DNS 插件一起装上
                install_acme "$provider" || { warn 'acme.sh 安装失败，无法在线签发。可改用「使用已有证书」——那条路不需要 acme.sh。'; continue; }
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
                    acme_explain_failure "$base/acme.log" "$provider" "$domain"
                    continue
                fi
                CERT_PROVIDER=$provider
                ;;
            2)
                install_acme "" || { warn 'acme.sh 安装失败，无法在线签发。可改用「使用已有证书」——那条路不需要 acme.sh。'; continue; }
                listener=$(port_listener 80)
                if [ -n "$listener" ]; then
                    warn "本机 80 端口正被 $listener 占用，HTTP 验证会失败。请选 DNS 验证或使用已有证书。"
                    continue
                fi
                info '正在通过 HTTP-01 验证签发...'
                if ! acme_issue_http "$domain" "$base"; then
                    acme_explain_failure "$base/acme.log" http "$domain"
                    continue
                fi
                ;;
            3)
                wiz_ask src_cert '证书文件路径（fullchain.pem）' ''
                wiz_ask src_key '私钥文件路径（privkey.pem）' ''
                if [ ! -s "$src_cert" ]; then
                    warn "证书文件不存在或为空：$src_cert"; continue
                fi
                if [ ! -s "$src_key" ]; then
                    warn "私钥文件不存在或为空：$src_key"; continue
                fi
                if ! cert_matches_domain "$src_cert" "$domain"; then
                    warn "证书不覆盖 $domain。该证书覆盖的主机名："
                    cert_hostnames "$src_cert" 2>/dev/null | sed 's/^/    /' | head -n 10 >&2
                    continue
                fi
                if ! openssl pkey -in "$src_key" -noout >/dev/null 2>&1; then
                    warn '私钥文件不是合法的 PEM 私钥。'; continue
                fi
                cp -f "$src_cert" "$base/fullchain.pem" && cp -f "$src_key" "$base/privkey.pem" ||
                    { warn '复制证书失败。'; continue; }
                chmod 600 "$base/"*.pem
                # 记录来源：以后每次部署都从源路径重新同步，这样面板续期后这里也跟着更新
                printf '%s\n%s\n' "$src_cert" "$src_key" >"$base/source"
                chmod 600 "$base/source"
                info "已导入现有证书（来源：$src_cert）。"
                info '该证书由其签发方（如宝塔/acme.sh）负责续期，本脚本每次部署时自动同步最新版本。'
                ;;
            *) warn '请输入 1、2 或 3。'; continue ;;
        esac
        cert_files_valid "$base/fullchain.pem" "$base/privkey.pem" && break
        warn '没有拿到可用证书，请重新选择。'
    done

    # 导入的证书由签发方续期，本脚本不注册 acme.sh 续期，只在部署时从来源同步
    if [ -f "$base/source" ]; then
        info '续期由证书签发方负责（如宝塔面板）。'
        return 0
    fi

    # DNS 验证的凭据：acme.sh 签发时会自动把 provider 的环境变量写进它自己的域名配置
    # （~/.acme.sh/<域名>_ecc/<域名>.conf），续期 cron 从那里读。这里核对一下确实存上了非空值，
    # 否则 60 天后续期会静默失败。
    if [ -n "$CERT_PROVIDER" ]; then
        local conf_saved=1 name
        for name in $(acme_dns_env_names "$CERT_PROVIDER"); do
            if ! grep -q "^${name}='.\+'" "$ACME_HOME/$domain""_ecc/$domain.conf" 2>/dev/null; then
                conf_saved=0
            fi
        done
        if [ "$conf_saved" = 1 ]; then
            info "已保存 $CERT_PROVIDER 凭据到 acme.sh，续期时会自动使用。"
        else
            local first_env
            first_env=$(acme_dns_env_names "$CERT_PROVIDER" | head -n1)
            warn "acme.sh 没有保存 $CERT_PROVIDER 的凭据，自动续期会失败。"
            warn "    手动修复：编辑 $ACME_HOME/${domain}_ecc/${domain}.conf，确认 $first_env='…' 非空。"
        fi
    fi

    # 已有证书（choice 3）由签发方续期，本脚本不注册 acme.sh 续期
    if [ "${choice:-}" = 3 ]; then
        info '使用外部签发的证书，续期由签发方负责。'
        return 0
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
