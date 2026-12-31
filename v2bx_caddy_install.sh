#!/bin/bash
# V2bX 伪装站一键部署（增强版）
#
# 用法（在 SSH 终端里，以 root 运行）：
#   bash v2bx_caddy_install.sh --check   只检查依赖，不改任何东西
#   bash v2bx_caddy_install.sh           交互式安装
#   bash v2bx_caddy_install.sh disguise  跳过 V2bX 安装，只（重新）配置伪装站
#
# 流程：
#   0. 检查依赖            1. 安装 V2bX（已安装则跳过）
#   2. 交互生成节点配置    3. 检测 80/443 占用 → 选伪装站后端
#   4. 签发证书            5. 建站（Caddy / 宝塔 / 1Panel）
#   6. 端到端验证
#
# 不要 `curl ... | bash`：交互需要终端，请先下载再审阅再运行。

red='\033[0;31m'
green='\033[0;32m'
yellow='\033[0;33m'
plain='\033[0m'

MODE=install
case ${1:-} in
    '')             MODE=install ;;
    --check)        MODE=check ;;
    disguise)       MODE=disguise ;;
    -h|--help)
        sed -n '2,16p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *)
        printf '用法：bash v2bx_caddy_install.sh [--check|disguise]\n' >&2; exit 2 ;;
esac

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd) || exit 1
REPO_RAW=https://raw.githubusercontent.com/llx1233/v2bx-caddy-enhanced/main
MODULE_DIR=$(mktemp -d) || exit 1
trap 'rm -rf -- "$MODULE_DIR"' EXIT

# ---------- 依赖 ----------
OFFICIAL=(scripts/install.sh scripts/initconfig.sh scripts/V2bX.sh)
LOCAL=(module/common.sh module/cert.sh module/caddy.sh module/panels.sh)
LEGACY_MODULE=module/caddy_disguise_module.sh   # 旧版模块，仅用于提示

prepare_modules() {
    local path dest
    for path in "${OFFICIAL[@]}" "${LOCAL[@]}"; do
        dest="$MODULE_DIR/${path##*/}"
        if [ -f "$SCRIPT_DIR/$path" ]; then
            cp -- "$SCRIPT_DIR/$path" "$dest" || return 1
        else
            # 单文件模式：只有入口脚本时从仓库拉依赖
            curl -fSL --retry 2 --connect-timeout 10 --max-time 60 "$REPO_RAW/$path" -o "$dest" || {
                printf '%b\n' "${red}无法下载 $REPO_RAW/$path${plain}" >&2
                printf '%b\n' "${yellow}请按 README 克隆完整仓库后重试。${plain}" >&2
                return 1
            }
        fi
        [ -s "$dest" ] || { printf '依赖为空：%s\n' "$path" >&2; return 1; }
        bash -n "$dest" || { printf '依赖语法错误：%s\n' "$path" >&2; return 1; }
    done
}

fail() { printf '%b\n' "${red}错误：$*${plain}" >&2; exit 1; }

printf '%b\n' "${green}V2bX 伪装站一键部署（增强版）${plain}"

# ---------- 步骤 0：依赖 ----------
printf '\n[步骤 0/6] 检查依赖...\n'
prepare_modules || fail '依赖准备失败，未做任何修改。'
# shellcheck source=/dev/null
source "$MODULE_DIR/common.sh"
source "$MODULE_DIR/cert.sh"
source "$MODULE_DIR/caddy.sh"
source "$MODULE_DIR/panels.sh"
for fn in wiz_ask port_listener cert_install caddy_setup panel_detected; do
    declare -F "$fn" >/dev/null || fail "缺少函数 $fn"
done

[ "$MODE" = check ] && { info '依赖检查通过；未执行安装或修改服务。'; exit 0; }

[ "$(id -u)" = 0 ] || fail '请以 root 运行。'
command -v ss >/dev/null 2>&1 || fail '缺少 ss 命令（iproute2）。'
command -v openssl >/dev/null 2>&1 || fail '缺少 openssl。'
command -v curl >/dev/null 2>&1 || fail '缺少 curl。'
command -v systemctl >/dev/null 2>&1 || fail '本脚本依赖 systemd。'

# 交互输入走 fd 3，三种来源按优先级：
#   1. stdin 是终端（SSH 里直接运行）        → 用 stdin
#   2. 有 /dev/tty（stdin 被管道占用，如 bash < answers.txt） → 用 /dev/tty
#   3. 都没有（cron/CI）                     → 用 stdin，读完即退出
# 注意：exec 失败会终止脚本，所以先在子 shell 里探测 /dev/tty 能否打开。
if [ -t 0 ]; then
    exec 3<&0
elif ( : </dev/tty ) 2>/dev/null; then
    exec 3</dev/tty
else
    exec 3<&0
fi

[ -f "$SCRIPT_DIR/$LEGACY_MODULE" ] &&
    warn "发现旧版模块 $LEGACY_MODULE，已不再使用，可以删除。"

# ---------- 步骤 1：V2bX ----------
printf '\n[步骤 1/6] V2bX 核心...\n'
if [ "$MODE" = disguise ]; then
    [ -x /usr/local/V2bX/V2bX ] || fail '未检测到 V2bX，请先不带 disguise 参数运行。'
    info 'disguise 模式：跳过 V2bX 安装和节点配置。'
elif [ -x /usr/local/V2bX/V2bX ]; then
    info 'V2bX 已安装，跳过安装。'
else
    wiz_confirm '安装 V2bX 核心（使用官方 install.sh）？' y || fail '已取消。'
    info '运行官方安装脚本...'
    if ! (cd "$MODULE_DIR" && bash ./install.sh <<< n); then
        fail 'V2bX 安装失败，请查看上方日志。'
    fi
    [ -x /usr/local/V2bX/V2bX ] || fail 'V2bX 安装后未找到可执行文件。'
fi

# ---------- 步骤 2：节点配置 ----------
printf '\n[步骤 2/6] 节点配置...\n'
if [ "$MODE" = disguise ]; then
    info 'disguise 模式：沿用现有 /etc/V2bX/config.json。'
else
    # shellcheck source=/dev/null
    source "$MODULE_DIR/initconfig.sh"
    if wiz_confirm '现在交互生成 /etc/V2bX/config.json（面板地址、API Key、节点 ID、协议）？' y; then
        generate_config_file <&3 || fail '节点配置生成失败。'
    else
        [ -f /etc/V2bX/config.json ] || fail '没有配置文件，V2bX 无法启动。'
        info '沿用现有 /etc/V2bX/config.json。'
    fi
fi
# 没有 IPv6 出口的机器：DNS 策略改 ipv4_only，否则每条连接先等 v6 超时
v2bx_apply_ipv4_only
systemctl enable V2bX >/dev/null 2>&1
systemctl is-active V2bX >/dev/null 2>&1 || { systemctl restart V2bX; sleep 3; }
systemctl is-active V2bX >/dev/null 2>&1 || {
    journalctl -u V2bX -n 15 --no-pager >&2 || true
    fail 'V2bX 未运行。常见原因：XBoard 里该节点的服务端端口是 80/443 或被占用，请改成空闲端口后重试。'
}

# ---------- 步骤 3：伪装站参数 ----------
printf '\n[步骤 3/6] 伪装站...\n'
step '--- 伪装站配置 ---'
DEFAULT_DOMAIN=$(config_cert_domain)
wiz_ask_domain DISGUISE_DOMAIN '伪装域名（节点域名，需已解析到本机）' "$DEFAULT_DOMAIN"

# 80/443 的占用情况决定后端
L80=$(port_listener 80); L443=$(port_listener 443)
V2BX_PORTS=$(v2bx_listen_ports)
printf '  80  端口：%s\n' "${L80:-空闲}"
printf '  443 端口：%s\n' "${L443:-空闲}"
printf '  V2bX 监听：%s\n' "${V2BX_PORTS:-未监听}"

if panel_owns_web_ports; then
    BACKEND=$PANEL_KIND
    case $BACKEND in
        bt)     info '检测到宝塔面板占用 80/443，将用它自带的 Nginx 建站。' ;;
        1panel) info '检测到 1Panel 占用 80/443，将用它自带的 OpenResty 建站。' ;;
    esac
    wiz_confirm "在 ${BACKEND} 中新建站点 ${DISGUISE_DOMAIN} 并配置伪装站？" y || fail '已取消。'
else
    panel_detected && info "检测到 ${PANEL_KIND}，但它没有占用 80/443，改用独立 Caddy。"
    BACKEND=caddy
    wiz_confirm '没有 Web 面板占用 80/443，使用独立 Caddy 做伪装站？' y || fail '已取消。'
fi

# ---------- 传输模式 ----------
# tcp : vmess/vless 直接跑在 TLS 上，没有 HTTP 层。XBoard 节点的传输协议选 tcp。
#       面板只有一个端口字段，所以 V2bX 监听端口 == 客户端连接端口。
#       伪装站仍建在 443 做掩护，但不转发流量（TLS 流量不是 HTTP，无法按路径分流）。
# ws  : WebSocket over TLS，由伪装站的 Web 服务按路径反代到 V2bX。
#       需要 XBoard 节点传输协议选 ws。
step '--- 传输模式 ---'
echo '  1. TCP + TLS（推荐：纯 TLS 流量，无 WebSocket 升级、无 HTTP 路径特征）'
echo '  2. WebSocket + TLS（经伪装站 Web 服务反代）'
while :; do
    wiz_ask TRANSPORT_CHOICE '请选择 [1-2]' 1
    case $TRANSPORT_CHOICE in
        1) TRANSPORT=tcp; break ;;
        2) TRANSPORT=ws;  break ;;
        *) warn '请输入 1 或 2。' ;;
    esac
done

# 对外端口：TCP 模式下 V2bX 要直接监听，固定建议 8443（443 留给伪装站，80 留给证书验证）
if [ "$TRANSPORT" = tcp ]; then
    DEFAULT_EXT=8443
elif [ "$BACKEND" = caddy ]; then
    DEFAULT_EXT=8443
    [ -z "$L443" ] && DEFAULT_EXT=443
else
    DEFAULT_EXT=443
fi
while :; do
    if [ "$TRANSPORT" = tcp ]; then
        wiz_ask_port EXT_PORT '客户端连接端口（= XBoard 节点端口，V2bX 直接监听）' "$DEFAULT_EXT"
    else
        wiz_ask_port EXT_PORT '客户端连接的对外端口' "$DEFAULT_EXT"
    fi
    # Caddy 模式下不能用 80（会挡住证书验证），443 被别的进程占了也不行
    if [ "$BACKEND" = caddy ]; then
        if [ "$EXT_PORT" = 80 ]; then
            warn 'Caddy 模式下请避开 80 端口（证书验证需要它），例如 443 或 8443。'; continue
        fi
        if [ "$TRANSPORT" = ws ] && [ -n "$L443" ] && [ "$EXT_PORT" = 443 ]; then
            warn "443 已被 $L443 占用，请换一个端口（如 8443）。"; continue
        fi
    fi
    # TCP 模式：V2bX 要自己绑这个端口；80/443 要留给证书验证和伪装站
    if [ "$TRANSPORT" = tcp ]; then
        if [ "$EXT_PORT" = 80 ] || [ "$EXT_PORT" = 443 ]; then
            warn 'TCP 模式下 V2bX 直接监听此端口，80/443 要留给证书验证和伪装站；请用空闲端口，例如 8443。'
            continue
        fi
        OWNER=$(port_listener "$EXT_PORT")
        case $OWNER in
            ''|V2bX) ;;
            *) warn "$EXT_PORT 已被 $OWNER 占用。TCP 模式下 V2bX 直接监听此端口，请换一个空闲端口，例如 8443。"; continue ;;
        esac
    fi
    break
done

if [ "$TRANSPORT" = tcp ]; then
    INT_PORT=$EXT_PORT     # 面板只有一个端口字段：V2bX 监听 == 客户端连接
    EXTRA_PROXY_PATHS=''
else
# 内部端口：V2bX 监听端口，来自面板下发的节点配置
case $V2BX_PORTS in
    ''|*' '*) INT_PORT='' ;;   # 未监听或多个端口，让用户填
    *)        INT_PORT=$V2BX_PORTS ;;
esac
while :; do
    wiz_ask_port INT_PORT 'V2bX 监听端口（XBoard 节点里填的服务端端口）' "${INT_PORT:-8443}"
    [ "$INT_PORT" = "$EXT_PORT" ] && { warn '对外端口和内部端口不能相同。'; continue; }
    if [ -z "$(port_listener "$INT_PORT" | grep V2bX)" ]; then
        warn "V2bX 没有监听 $INT_PORT。请确认 XBoard 里的节点端口。"
        wiz_confirm '仍要使用这个端口？' n || continue
    fi
    break
done

# 面板里自定义的 WS 路径
wiz_ask EXTRA_PATHS '面板里自定义的 WS/gRPC 路径（多个用空格分隔，没有就直接回车）' ''
EXTRA_PROXY_PATHS=''
for p in $EXTRA_PATHS; do
    case $p in
        /*) EXTRA_PROXY_PATHS="$EXTRA_PROXY_PATHS $p" ;;
        *)  warn "路径 $p 已忽略（必须以 / 开头）。" ;;
    esac
done
fi

step '--- 确认伪装站配置 ---'
printf '  域名：%s\n' "$DISGUISE_DOMAIN"
printf '  传输：%s\n' "$TRANSPORT"
printf '  后端：%s\n' "$BACKEND"
printf '  客户端连接：%s:%s\n' "$DISGUISE_DOMAIN" "$EXT_PORT"
if [ "$TRANSPORT" = tcp ]; then
    printf '  V2bX 直接监听 %s（TLS 终止在 V2bX；伪装站建在 443 做掩护，不转发流量）\n' "$INT_PORT"
else
    printf '  转发到 V2bX：127.0.0.1:%s\n' "$INT_PORT"
    printf '  代理路径：%s\n' "$(echo "${DEFAULT_PROXY_PATHS:-} ${EXTRA_PROXY_PATHS}" | tr -s ' ')"
fi
case $BACKEND in
    bt|1panel) [ "$TRANSPORT" = ws ] && printf '  访问 80 端口会跳转到 %s\n' "$EXT_PORT" ;;
esac
wiz_confirm '开始部署？' y || fail '已取消，未做任何修改。'

# ---------- 步骤 4：证书 ----------
printf '\n[步骤 4/6] 证书...\n'
# V2bX 的 http 证书模式会抢 80 端口：80 被占用时改成 self，由本脚本提供证书
if [ "$(v2bx_cert_mode)" = http ] && [ -n "$L80" ]; then
    v2bx_switch_certmode_to_self
fi
cert_install "$DISGUISE_DOMAIN" || fail '证书获取失败。'
# TCP 模式：V2bX 自己做 TLS 终止，必须用 self 模式读本地证书（http 模式会去抢 80 端口做验证）
if [ "$TRANSPORT" = tcp ]; then
    FORCE_CERTMODE_SELF=1
    v2bx_switch_certmode_to_self
fi
# V2bX 用 self 模式时读取固定路径
if [ "$(v2bx_cert_mode)" = self ]; then
    cert_deliver "$DISGUISE_DOMAIN" /etc/V2bX/fullchain.cer /etc/V2bX/cert.key
    systemctl restart V2bX; sleep 3
fi

# ---------- 步骤 5：建站 ----------
printf '\n[步骤 5/6] 建站...\n'
# TCP 模式：伪装站固定在 443 做掩护（不转发），V2bX 自己在 EXT_PORT 上做 TLS
if [ "$TRANSPORT" = tcp ]; then
    SITE_PORT=443
    if [ "$BACKEND" = caddy ] && [ -n "$L443" ]; then
        # 没有 Web 面板却有别的东西占了 443：Caddy 没地方放伪装页，只能跳过伪装站
        warn "443 已被 $L443 占用，且不是宝塔/1Panel，无法放置伪装站。V2bX 仍会在 $EXT_PORT 上提供 TLS。"
        SITE_PORT=''
    fi
    if [ "$SITE_PORT" = 443 ] && [ "$EXT_PORT" = 443 ]; then
        warn 'TCP 模式下客户端端口不能是 443（伪装站需要它）。'; fail '请重新运行并选择其他端口，例如 8443。'
    fi
else
    SITE_PORT=$EXT_PORT
fi
if [ -n "$SITE_PORT" ]; then
    case $BACKEND in
        caddy)  caddy_setup "$DISGUISE_DOMAIN" "$SITE_PORT" "$INT_PORT" "$TRANSPORT" ;;
        bt)     bt_setup "$DISGUISE_DOMAIN" "$SITE_PORT" "$INT_PORT" "$TRANSPORT" ;;
        1panel) op_setup "$DISGUISE_DOMAIN" "$SITE_PORT" "$INT_PORT" "$TRANSPORT" ;;
        *)      fail "未知后端 $BACKEND" ;;
    esac || fail '伪装站部署失败。'
fi

# ---------- 步骤 6：验证 ----------
printf '\n[步骤 6/6] 验证...\n'
VERIFY_OK=1
check() {  # 名称 命令...
    local name=$1; shift
    if "$@" >/dev/null 2>&1; then
        printf '  %b[通过]%b %s\n' "$green" "$plain" "$name"
    else
        printf '  %b[失败]%b %s\n' "$red" "$plain" "$name"
        VERIFY_OK=0
    fi
}

check 'V2bX 运行中' systemctl is-active V2bX
if [ "$TRANSPORT" = tcp ]; then
    # TCP 模式：V2bX 自己绑 EXT_PORT 做 TLS
    V2BX_OWNER=$(port_listener "$EXT_PORT" | grep -c V2bX)
    if [ "$V2BX_OWNER" -ge 1 ]; then
        printf '  %b[通过]%b V2bX 监听 %s\n' "$green" "$plain" "$EXT_PORT"
    else
        printf '  %b[失败]%b V2bX 未监听 %s（XBoard 节点端口要填 %s）\n' "$red" "$plain" "$EXT_PORT" "$EXT_PORT"
        VERIFY_OK=0
    fi
    # TLS 直连 V2bX：证书受信任、且不是 HTTP（空回复 = 对的）
    if timeout 10 openssl s_client -connect "127.0.0.1:$EXT_PORT" -servername "$DISGUISE_DOMAIN" -brief </dev/null 2>/dev/null |
            grep -qiE 'verification.*ok|ok'; then
        printf '  %b[通过]%b V2bX TLS 握手（证书受信任）\n' "$green" "$plain"
    else
        printf '  %b[失败]%b V2bX TLS 握手\n' "$red" "$plain"
        VERIFY_OK=0
    fi
    HTTP_REPLY=$(timeout 6 curl -sS --connect-timeout 4 -o /dev/null -w '%{http_code}' \
        "https://${DISGUISE_DOMAIN}:${EXT_PORT}/" 2>/dev/null || true)
    if [ -z "$HTTP_REPLY" ] || [ "$HTTP_REPLY" = 000 ]; then
        printf '  %b[通过]%b %s 不响应 HTTP（纯 TLS，无 HTTP 特征）\n' "$green" "$plain" "$EXT_PORT"
    else
        printf '  %b[失败]%b %s 响应了 HTTP（%s），协议可能仍是 ws\n' "$red" "$plain" "$EXT_PORT" "$HTTP_REPLY"
        VERIFY_OK=0
    fi
fi
if [ -n "$SITE_PORT" ]; then
case $BACKEND in
    caddy)  check 'Caddy 运行中' systemctl is-active caddy ;;
    bt)     WEB_LISTENER=$(port_listener "$SITE_PORT")
            case $WEB_LISTENER in
                *nginx*) printf '  %b[通过]%b Nginx 监听伪装站端口\n' "$green" "$plain" ;;
                *) printf '  %b[失败]%b Nginx 监听伪装站端口（实际：%s）\n' "$red" "$plain" "${WEB_LISTENER:-无}"; VERIFY_OK=0 ;;
            esac ;;
    1panel) WEB_LISTENER=$(port_listener "$SITE_PORT")
            case $WEB_LISTENER in
                *nginx*|*openresty*) printf '  %b[通过]%b OpenResty 监听伪装站端口\n' "$green" "$plain" ;;
                *) printf '  %b[失败]%b OpenResty 监听伪装站端口（实际：%s）\n' "$red" "$plain" "${WEB_LISTENER:-无}"; VERIFY_OK=0 ;;
            esac ;;
esac
fi
check '证书与域名匹配' cert_matches_domain "$CERT_HOME/$DISGUISE_DOMAIN/fullchain.pem" "$DISGUISE_DOMAIN"
# 证书链：只验证 fullchain 内部「服务器证书 → 中间证书」能接上，不去网络取根证书。
# openssl verify -untrusted 会尝试联网补全链并长时间挂起，所以加超时并禁用 AIA。
CERT_CHAIN_OK=0
if timeout 10 openssl verify -no_build_time -partial_chain -untrusted \
        "$CERT_HOME/$DISGUISE_DOMAIN/fullchain.pem" \
        "$CERT_HOME/$DISGUISE_DOMAIN/fullchain.pem" >/dev/null 2>&1; then
    CERT_CHAIN_OK=1
fi
# 上面那条在某些 openssl 版本上不认 -no_build_time，退回到检查文件里确实有 ≥2 张证书
if [ "$CERT_CHAIN_OK" = 0 ]; then
    n_certs=$(grep -c 'BEGIN CERTIFICATE' "$CERT_HOME/$DISGUISE_DOMAIN/fullchain.pem" 2>/dev/null || echo 0)
    [ "${n_certs:-0}" -ge 2 ] && CERT_CHAIN_OK=1
fi
if [ "$CERT_CHAIN_OK" = 1 ]; then
    printf '  %b[通过]%b 证书链完整\n' "$green" "$plain"
else
    printf '  %b[失败]%b 证书链不完整（fullchain 里应包含服务器证书 + 中间证书）\n' "$red" "$plain"
    VERIFY_OK=0
fi
if [ -n "$SITE_PORT" ]; then
# 不加 -k：客户端必须信任证书。先走本机回环，排除 DNS / 云防火墙的影响
HTTPS_CODE=$(curl -sS --connect-timeout 5 --max-time 10 -o /dev/null -w '%{http_code}' \
    --resolve "${DISGUISE_DOMAIN}:${SITE_PORT}:127.0.0.1" \
    "https://${DISGUISE_DOMAIN}:${SITE_PORT}/" 2>/dev/null || true)
if [ "$HTTPS_CODE" = 200 ]; then
    printf '  %b[通过]%b 伪装页返回 200\n' "$green" "$plain"
else
    printf '  %b[失败]%b 伪装页返回 %s（需要 200）\n' "$red" "$plain" "${HTTPS_CODE:-无响应}"
    VERIFY_OK=0
fi
fi

printf '\n'
if [ "$VERIFY_OK" = 1 ]; then
    info '伪装站部署完成。'
else
    warn '部分检查未通过。常见原因：云防火墙/安全组没放行对外端口、DNS 还没生效。请看上方日志。'
fi
printf '\n客户端节点参数（在 XBoard 节点里填写）：\n'
printf '  地址：%s    端口：%s\n' "$DISGUISE_DOMAIN" "$EXT_PORT"
printf '  TLS：开启    SNI：%s    传输：%s\n' "$DISGUISE_DOMAIN" "$TRANSPORT"
if [ "$TRANSPORT" = tcp ]; then
    printf '  V2bX 直接监听 %s，节点端口填 %s（两者相同）\n' "$INT_PORT" "$INT_PORT"
    printf '  伪装站在 443（https://%s/），不转发流量\n' "$DISGUISE_DOMAIN"
else
    printf '  服务端监听端口：%s（V2bX 实际监听的端口）\n' "$INT_PORT"
    [ -n "${EXTRA_PROXY_PATHS// /}" ] && printf '  自定义路径：%s\n' "$EXTRA_PROXY_PATHS"
    printf '\n如果 XBoard 节点端口不是 %s，改成它后重启：systemctl restart V2bX\n' "$INT_PORT"
fi
