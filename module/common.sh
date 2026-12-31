#!/bin/bash
# v2bx-caddy-enhanced 共享工具：输出、交互输入、只读探测、伪装页。
# 本文件只被入口脚本 source，不会单独执行。

red='\033[0;31m'
green='\033[0;32m'
yellow='\033[0;33m'
plain='\033[0m'

WIZ_FD=${WIZ_FD:-3}

info() { printf '%b\n' "${green}$*${plain}"; }
warn() { printf '%b\n' "${yellow}$*${plain}"; }
die()  { printf '%b\n' "${red}错误：$*${plain}" >&2; exit 1; }
step() { printf '\n%b\n' "${green}$*${plain}"; }

# wiz_ask 变量名 提示 [默认值]
# 固定从 fd 3 读一行：fd 3 是终端时提示写到终端，否则写到 stderr。
# 这样 SSH 终端和 `bash x.sh < answers.txt` 两种运行方式都能工作。
wiz_ask() {
    local __var=$1 __prompt=$2 __def=${3:-} __in
    if { true <&"$WIZ_FD"; } 2>/dev/null && [ -t "$WIZ_FD" ]; then
        # fd 3 是终端：提示直接写到它，和输入在同一处
        printf '%s%s: ' "$__prompt" "${__def:+[$__def] }" >&"$WIZ_FD"
    else
        # fd 3 是管道/文件（自动化）：提示写到 stderr，不打断输入流
        printf '%s%s: ' "$__prompt" "${__def:+[$__def] }" >&2
    fi
    if ! IFS= read -r __in <&"$WIZ_FD" 2>/dev/null; then
        printf '%b\n' "${red}输入已结束，向导退出。${plain}" >&2
        exit 130
    fi
    __in=${__in%$'\r'}
    printf -v "$__var" '%s' "${__in:-$__def}"
}

# wiz_ask_secret 变量名 提示 [默认值]：同 wiz_ask，但终端下不回显输入（Token/密钥）
wiz_ask_secret() {
    local __var=$1 __prompt=$2 __def=${3:-} __in
    if { true <&"$WIZ_FD"; } 2>/dev/null && [ -t "$WIZ_FD" ]; then
        printf '%s%s: ' "$__prompt" "${__def:+[$__def] }" >&"$WIZ_FD"
        IFS= read -r -s __in <&"$WIZ_FD" || { printf '%b\n' "${red}输入已结束，向导退出。${plain}" >&2; exit 130; }
        printf '\n' >&"$WIZ_FD"
    else
        printf '%s%s: ' "$__prompt" "${__def:+[$__def] }" >&2
        IFS= read -r __in <&"$WIZ_FD" || { printf '%b\n' "${red}输入已结束，向导退出。${plain}" >&2; exit 130; }
    fi
    __in=${__in%$'\r'}
    printf -v "$__var" '%s' "${__in:-$__def}"
}

# wiz_confirm 问题 [默认值]：返回 0 表示确认
wiz_confirm() {
    local __answer
    wiz_ask __answer "$1 (y/n)" "${2:-y}"
    case $__answer in
        y|Y|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

# wiz_ask_port 变量名 提示 默认值：只接受 1-65535
wiz_ask_port() {
    local __value
    while :; do
        wiz_ask __value "$2" "$3"
        if [[ $__value =~ ^[0-9]+$ ]] && (( __value >= 1 && __value <= 65535 )); then
            printf -v "$1" '%s' "$__value"
            return 0
        fi
        warn '请输入 1-65535 之间的端口号。'
    done
}

# wiz_ask_domain 变量名 提示 [默认值]：校验主机名格式并转为小写
wiz_ask_domain() {
    local __value
    while :; do
        wiz_ask __value "$2" "$3"
        __value=${__value,,}
        if [[ $__value =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]; then
            printf -v "$1" '%s' "$__value"
            return 0
        fi
        warn '域名格式不正确，例如 node1.example.com。'
    done
}

# ---- 只读探测（任何情况下都返回 0）----
port_listener() {  # 端口 → "进程名"（如 nginx / V2bX）；无监听时输出空
    { ss -ltnpH "sport = :$1" 2>/dev/null || true; } |
        awk -F'"' '/users:/ { print $2 }' | head -n 1
}

v2bx_cert_mode() {  # config.json 里第一个 CertMode
    # 取冒号后引号里的值。注意 awk 里 \t 不是 tab，用 [[:space:]]
    awk 'match($0, /"CertMode"[[:space:]]*:[[:space:]]*"[a-z]+"/) {
        s = substr($0, RSTART, RLENGTH)
        sub(/^.*:[[:space:]]*"/, "", s); sub(/"$/, "", s)
        print s; exit }' /etc/V2bX/config.json 2>/dev/null
    return 0
}

config_cert_domain() {  # config.json 里第一个 CertDomain
    awk 'match($0, /"CertDomain"[[:space:]]*:[[:space:]]*"[^"]+"/) {
        s = substr($0, RSTART, RLENGTH)
        sub(/^.*:[[:space:]]*"/, "", s); sub(/"$/, "", s)
        print s; exit }' /etc/V2bX/config.json 2>/dev/null
    return 0
}

v2bx_listen_ports() {  # V2bX 当前监听的 TCP 端口，去重、空格分隔
    { ss -ltnpH 2>/dev/null || true; } |
        awk '/"V2bX"/ { n = split($4, a, ":"); print a[n] }' | sort -un | tr '\n' ' ' |
        sed 's/ $//'
    return 0
}

host_has_ipv6() {
    # 内核有 v6 栈 ≠ 有 v6 连通性。必须有全局地址 + 能路由到公网，否则 sing-box 拿到 AAAA
    # 后每次 dial 都先撞一次 network is unreachable 再回退 v4，每条连接多等 ~200ms。
    [ -s /proc/net/if_inet6 ] || return 1
    ip -6 addr show scope global 2>/dev/null | grep -q inet6 || return 1
    ip -6 route show default 2>/dev/null | grep -q '^default' || return 1
    return 0
}

# 这台机器的 V2bX 内嵌 sing-box 是否认识 outbound 里的 domain_resolver。
# domain_resolver 是 sing-box 1.12+ 的字段（V2bX >= v0.3 左右）；旧版（如 V2bX v0.1.5 / sing-box 1.10）
# 看到它会报 "unknown field \"domain_resolver\"" 并拒绝启动。直接查二进制里的字段名，比猜版本号可靠。
v2bx_sing_has_domain_resolver() {
    [ -x /usr/local/V2bX/V2bX ] || return 1
    { strings /usr/local/V2bX/V2bX 2>/dev/null || cat /usr/local/V2bX/V2bX; } |
        grep -q 'json:"domain_resolver' 
    return $?
}

# 官方 initconfig.sh 只为新版 sing-box 写配置。旧版 V2bX 上要剥掉它不认识的字段：
# 旧版的 DNS 策略只看顶层 dns.strategy，outbound 不需要（也不认）domain_resolver。
v2bx_strip_domain_resolver() {
    local f=/etc/V2bX/sing_origin.json
    [ -s "$f" ] || return 0
    grep -q '"domain_resolver"' "$f" || return 0
    v2bx_sing_has_domain_resolver && return 0
    cp -a "$f" "$f.bak.$(date +%Y%m%d%H%M%S)"
    if python3 - "$f" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
changed = False
for ob in d.get("outbounds", []):
    if isinstance(ob, dict) and "domain_resolver" in ob:
        del ob["domain_resolver"]; changed = True
if changed:
    d.setdefault("dns", {}).setdefault("strategy", "ipv4_only")
    json.dump(d, open(p, "w", encoding="utf-8"), indent=2, ensure_ascii=False)
sys.exit(0 if changed else 1)
PY
    then
        info '本机 V2bX 内嵌的 sing-box 较旧，已移除它不认识的 domain_resolver 字段。'
    fi
    return 0
}

# VPS 没有 IPv6 出口时，把 sing_origin.json 的 DNS 策略改成 ipv4_only。
# 官方 initconfig.sh 生成的是 prefer_ipv4：仍会解析 AAAA 并尝试 v6。
# 用 python 改 JSON 而不是 sed：真实配置里 "strategy":"x" 和 "strategy": "x" 都有。
v2bx_apply_ipv4_only() {
    local f=/etc/V2bX/sing_origin.json
    [ -s "$f" ] || return 0
    v2bx_strip_domain_resolver
    host_has_ipv6 && { info '检测到 IPv6 可用，保持现有 DNS 策略。'; return 0; }
    local supports_dr=0
    v2bx_sing_has_domain_resolver && supports_dr=1
    cp -a "$f" "$f.bak.$(date +%Y%m%d%H%M%S)"
    if python3 - "$f" "$supports_dr" <<'PY'
import json, sys
p, supports_dr = sys.argv[1], sys.argv[2] == "1"
d = json.load(open(p, encoding="utf-8"))
dns = d.setdefault("dns", {})
if not dns.get("servers"):
    dns["servers"] = [{"tag": "cf", "address": "1.1.1.1"}]
tag = dns["servers"][0].get("tag", "cf")
changed = dns.get("strategy") != "ipv4_only"
dns["strategy"] = "ipv4_only"
# 只有新版 sing-box 才有 outbound 级的 domain_resolver；旧版不认这个字段
if supports_dr:
    for ob in d.get("outbounds", []):
        if isinstance(ob, dict) and ob.get("type") == "direct" and "domain_resolver" in ob:
            dr = ob["domain_resolver"]
            if dr.get("strategy") != "ipv4_only":
                dr["strategy"] = "ipv4_only"; changed = True
            dr.setdefault("server", tag)
json.dump(d, open(p, "w", encoding="utf-8"), indent=2, ensure_ascii=False)
sys.exit(0 if changed else 1)
PY
    then
        info '本机没有 IPv6 出口，已将 V2bX DNS 策略改为 ipv4_only（避免每次连接先等 IPv6 超时）。'
    else
        info 'DNS 策略已是 ipv4_only。'
    fi
    return 0
}

host_ipv4_addrs() {
    { ip -4 -o addr show scope global 2>/dev/null || true; } | awk '{print $4}' | cut -d/ -f1
}

# 列出证书覆盖的所有主机名：SAN（DNS:）里的条目 + 主体 CN。现代证书以 SAN 为准。
cert_hostnames() {  # 证书文件
    [ -s "$1" ] || return 1
    {
        openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null |
            grep -oE 'DNS:[^,]+' | sed 's/^DNS://' |
            tr 'A-Z' 'a-z'
        openssl x509 -in "$1" -noout -subject 2>/dev/null |
            sed -n 's/.*CN *= *\([^,]*\).*/\1/p' | tr 'A-Z' 'a-z'
    } | grep -v '^$'
    return 0
}

# 证书是否覆盖该域名：精确匹配，或通配符 *.example.com 匹配一级子域。
# 通配符只匹配一层（*.lilizy.com 覆盖 hk02.lilizy.com，不覆盖 a.b.lilizy.com）。
cert_matches_domain() {  # 证书文件 域名
    local cert=$1 domain=${2,,} name wildcard
    [ -s "$cert" ] || return 1
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        if [ "$name" = "$domain" ]; then
            return 0
        fi
        case $name in
            '*.'*)
                wildcard=${name#\*.}              # example.com
                case $domain in
                    *.*."$wildcard") ;;             # 二级以上子域，不匹配
                    *."$wildcard") return 0 ;;     # 一级子域，匹配
                esac
                ;;
        esac
    done < <(cert_hostnames "$cert")
    return 1
}

# 当 80 端口被面板持有时，V2bX 的 http 证书模式会不断重试并触发 Let's Encrypt 限流。
# 询问后改成 self：V2bX 直接读取 /etc/V2bX 下的证书文件，由向导负责签发和续期。
v2bx_switch_certmode_to_self() {
    local mode backup
    mode=$(v2bx_cert_mode)
    [ "$mode" = self ] && return 0
    if [ "$mode" = http ]; then
        warn 'V2bX 证书模式为 http，但 80 端口已被占用：HTTP-01 验证会失败并反复重试，可能触发 Let’s Encrypt 限流。'
    elif [ -n "$FORCE_CERTMODE_SELF" ]; then
        warn "V2bX 证书模式为 ${mode:-none}；TCP 模式下 V2bX 自己做 TLS，需要改为 self 读取本地证书。"
    else
        return 0
    fi
    wiz_confirm '把 /etc/V2bX/config.json 中的 CertMode 改为 self，改用本向导签发的证书文件？' y ||
        die '已取消。请自行调整证书模式后再运行。'
    backup="/etc/V2bX/config.json.bak.$(date +%Y%m%d%H%M%S)"
    cp -a /etc/V2bX/config.json "$backup" || die '备份 config.json 失败。'
    sed -i 's/"CertMode"[[:space:]]*:[[:space:]]*"[a-z]*"/"CertMode": "self"/g' /etc/V2bX/config.json
    if [ "$(v2bx_cert_mode)" != self ]; then
        die "修改 CertMode 失败，原文件备份在 $backup。"
    fi
    info "已改为 self（备份：$backup），重启 V2bX..."
    systemctl restart V2bX
    sleep 4
    if ! systemctl is-active V2bX >/dev/null 2>&1; then
        journalctl -u V2bX -n 15 --no-pager >&2 || true
        die 'V2bX 重启后未运行。若日志出现 bind: address already in use，说明 XBoard 中该节点端口是 80/443 或面板端口，请改为空闲端口（例如 8443）后重新运行。'
    fi
}

# ---- 伪装页 ----
write_disguise_page() {  # 目录
    mkdir -p "$1" || return 1
    cat >"$1/index.html" <<'HTML'
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Service Status</title>
<style>
body{font-family:system-ui,-apple-system,"Segoe UI",sans-serif;margin:0;padding:60px 20px;background:#f7f7f7;color:#333}
main{max-width:640px;margin:0 auto}h1{font-size:24px;margin:0 0 12px}
p{line-height:1.7;color:#555}footer{color:#999;font-size:13px;margin-top:48px;border-top:1px solid #ddd;padding-top:16px}
</style>
</head>
<body><main>
<h1>Service Status</h1>
<p>All systems are operating normally. This page is served for monitoring and maintenance purposes.</p>
<footer>Last updated: __DATE__</footer>
</main></body></html>
HTML
    sed -i "s|__DATE__|$(date +%Y-%m-%d)|" "$1/index.html"
    chmod 755 "$1" "$1/.." 2>/dev/null || true
    chmod 644 "$1/index.html"
}
