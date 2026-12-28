#!/bin/bash
# ============================================================
# V2bX + Caddy 伪装站 一键部署脚本 (增强版 v1.2)
# 
# 用法:
#   bash v2bx_caddy_install.sh              # 交互式终端执行（推荐）
#   curl -fsSL URL/script.sh -o tmp.sh && bash tmp.sh  # 下载后执行
#   
# ⚠️ 不要直接 curl ... | bash，stdin会被重定向导致read失败！
#    如需管道模式，加 --non-interactive flag 或先下载到文件再执行。
#
# 流程:
#   1. 检测/安装 V2bX 核心 (调用官方 install.sh)
#   2. 交互式生成 XBoard/V2bX 节点配置 (原 initconfig.sh 逻辑)
#   3. 一键部署 Caddy 伪装站 (TLS终止 + 静态回落页 + vmess路径反代)
#   4. 端到端验证
# ============================================================

set -e

red='\033[0;31m'
green='\033[0;32m'
yellow='\033[0;33m'
plain='\033[0m'

WORKDIR="/root/v2bx_caddy_setup"
MODULE_DIR="$WORKDIR/modules"
REPO_RAW="https://raw.githubusercontent.com/llx1233/v2bx-caddy-enhanced/master"

mkdir -p "$WORKDIR" "$MODULE_DIR"

# ---- 检测是否支持交互模式（检查 /dev/tty 可读性）----
detect_interactive() {
    if [ -e /dev/tty ] && read -r -n 0 </dev/tty 2>/dev/null; then
        INTERACTIVE=1
    elif [ ! -t 0 ]; then
        # stdin不是终端，尝试用/dev/tty兜底
        if [ -e /dev/tty ]; then
            INTERACTIVE=1
        else
            INTERACTIVE=0
        fi
    else
        INTERACTIVE=0
    fi
}

# ---- 安全read封装：优先从/dev/tty读，回退到stdin ----
safe_read_var() {
    local prompt="$1" var_name="$2" default="${3:-}" input
    
    if [ "$INTERACTIVE" = "1" ]; then
        read -rp "$prompt" input </dev/tty 2>/dev/null || true
    else
        read -r input <&0 2>/dev/null || true
    fi
    
    eval "\$var_name=\${input:-$default}"
}

echo -e "${green}"
echo "╔══════════════════════════════════════════╗"
echo "║   V2bX + Caddy 伪装站 一键部署 (增强版)   ║"
echo "╚══════════════════════════════════════════╝"
echo -e "$plain"

detect_interactive

if [ "$INTERACTIVE" = "0" ]; then
    echo -e "${red}⚠️ 当前为非交互模式（stdin被重定向）。${plain}"
    echo -e "${yellow}   交互式脚本需要键盘输入。请先下载到文件再执行：${plain}"
    echo -e "${yellow}   curl -fsSL <url>/v2bx_caddy_install.sh -o /tmp/install.sh && bash /tmp/install.sh${plain}"
    echo ""
    read -rp "按回车继续（将使用默认配置）: " _go </dev/tty 2>/dev/null || exit 1
fi

# ---------- Step 0: 下载依赖脚本 ----------
echo -e "${yellow}[步骤 0/4] 下载官方脚本...${plain}"
for f in install.sh initconfig.sh V2bX.sh; do
    curl -fsSL --max-time 60 "$REPO_RAW/$f" -o "$MODULE_DIR/$f" 2>/dev/null || {
        echo -e "${red}下载 $f 失败，尝试从本地scripts目录复制...${plain}"
        cp "scripts/$f" "$MODULE_DIR/$f" 2>/dev/null || true
    }
done

# ---------- Step 1: 安装 V2bX ----------
echo ""
echo -e "${yellow}[步骤 1/4] 安装/更新 V2bX 核心...${plain}"
if [ ! -f /usr/local/V2bX/V2bX ]; then
    echo "检测到 V2bX 未安装，开始安装..."
    # 传n跳过自动配置生成（我们自己控制）
    yes n | bash "$MODULE_DIR/install.sh" 2>&1 | tail -15
else
    echo "V2bX 已存在，跳过安装步骤"
fi

# ---------- Step 2: 交互式生成节点配置 ----------
echo ""
echo -e "${yellow}[步骤 2/4] 交互式生成 V2bX 节点配置...${plain}"
echo "(此步使用官方 initconfig.sh 逻辑，按提示填写即可)"
echo ""

source "$MODULE_DIR/initconfig.sh" 2>/dev/null || true
generate_config_file </dev/tty 2>&1 | tee /tmp/v2bx_init.log || true

# ---------- Step 3: Caddy 伪装站部署 ----------
echo ""
echo -e "${yellow}[步骤 3/4] 部署 Caddy 伪装站...${plain}"
source "$MODULE_DIR/caddy_disguise_module.sh" 2>/dev/null || {
    echo -e "${red}Caddy模块加载失败！${plain}"
    exit 1
}

setup_caddy_disguise </dev/tty 2>&1 | tee /tmp/caddy_setup.log || true

# ---------- Step 4: 端到端验证 ----------
echo ""
echo -e "${yellow}[步骤 4/4] 端到端验证...${plain}"
sleep 3

SERVICES_OK=true

for svc in V2bX caddy; do
    if systemctl is-active "$svc" >/dev/null 2>&1; then
        echo -e "${green}  ✅ $svc: active${plain}"
    else
        echo -e "${red}  ❌ $svc: inactive${plain}"
        SERVICES_OK=false
    fi
done

# Test disguise page access
DOMAIN=$(grep -oP '"CertDomain":\s*"\K[^"]+' /etc/V2bX/config.json 2>/dev/null | head -1)
if [ -n "$DOMAIN" ]; then
    PORT=8443
    if ss -tlnp | grep -q ":$PORT "; then
        HTTP=$(curl -sk --max-time 10 -o /dev/null -w '%{http_code}' "https://${DOMAIN}:${PORT}/" 2>/dev/null)
        if [ "$HTTP" = "200" ]; then
            echo -e "${green}  ✅ 伪装站 https://${DOMAIN}:${PORT} → HTTP 200${plain}"
        else
            echo -e "${yellow}  ⚠️  伪装站返回 HTTP $HTTP (证书可能未签发，稍后重试)${plain}"
        fi
    fi
fi

echo ""
if [ "$SERVICES_OK" = true ]; then
    echo -e "${green}🎉 全部部署完成！${plain}"
    echo -e "${green}   管理命令: V2bX start/stop/restart/log${plain}"
    echo -e "${green}   Caddy日志: journalctl -u caddy -f${plain}"
    echo -e "${green}   回滚Caddy: systemctl disable --now caddy && rm /etc/systemd/system/caddy.service${plain}"
else
    echo -e "${red}⚠️  部分服务异常，请检查上方错误信息${plain}"
fi

rm -rf "$MODULE_DIR"
