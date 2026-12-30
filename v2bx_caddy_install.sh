#!/bin/bash
# ============================================================
# V2bX + Caddy 伪装站 一键部署脚本 (增强版 v1.2)
# 
# 用法:
#   bash v2bx_caddy_install.sh              # 交互式终端执行（推荐）
#   bash v2bx_caddy_install.sh --check     # 仅检查依赖，不安装
# 请先下载并检查脚本，再从 SSH 终端运行。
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

case ${1:-} in
    ''|--check) ;;
    *) printf '用法：bash v2bx_caddy_install.sh [--check]
' >&2; exit 2 ;;
esac
if [[ -z ${BASH_SOURCE[0]:-} ]]; then
    printf '请先下载并审阅脚本，再用 bash v2bx_caddy_install.sh 运行。
' >&2
    exit 2
fi
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_RAW="https://raw.githubusercontent.com/llx1233/v2bx-caddy-enhanced/main"
MODULE_DIR=$(mktemp -d)
trap 'rm -rf -- "$MODULE_DIR"' EXIT

prepare_modules() {
    local path dest
    for path in scripts/install.sh scripts/initconfig.sh scripts/V2bX.sh module/caddy_disguise_module.sh; do
        dest="$MODULE_DIR/${path##*/}"
        if [[ -f "$SCRIPT_DIR/$path" ]]; then
            cp -- "$SCRIPT_DIR/$path" "$dest" || return 1
        else
            curl -fSL --retry 2 --connect-timeout 10 --max-time 60 "$REPO_RAW/$path" -o "$dest" || {
                printf '无法下载 %s，已停止安装。请按 README 克隆完整仓库后重试。
' "$REPO_RAW/$path" >&2
                return 1
            }
        fi
        [[ -s "$dest" ]] && bash -n "$dest" || { printf '依赖无效：%s
' "$path" >&2; return 1; }
    done
}

echo '[步骤 0/4] 准备并检查安装依赖...'
prepare_modules || exit 1
source "$MODULE_DIR/initconfig.sh"
source "$MODULE_DIR/caddy_disguise_module.sh"
for fn in generate_config_file setup_caddy_disguise; do
    declare -F "$fn" >/dev/null || { printf '缺少配置函数：%s
' "$fn" >&2; exit 1; }
done
if [[ ${1:-} == --check ]]; then
    echo '依赖检查通过；未执行安装或修改服务。'
    exit 0
fi
[[ $EUID == 0 ]] || { echo '请以 root 运行安装。' >&2; exit 1; }
exec 3<>/dev/tty || { echo '安装向导需要交互终端，请在 SSH 终端中运行。' >&2; exit 1; }
# ---------- Step 1: 安装 V2bX ----------
echo ""
echo -e "${yellow}[步骤 1/4] 安装/更新 V2bX 核心...${plain}"
if [ ! -f /usr/local/V2bX/V2bX ]; then
    echo "检测到 V2bX 未安装，开始安装..."
    # 传n跳过自动配置生成（我们自己控制）
    (cd "$MODULE_DIR" && bash ./install.sh <<< n)
    [[ -x /usr/local/V2bX/V2bX ]] || { echo "V2bX 安装未完成" >&2; exit 1; }
else
    echo "V2bX 已存在，跳过安装步骤"
fi

# ---------- Step 2: 交互式生成节点配置 ----------
echo ""
echo -e "${yellow}[步骤 2/4] 交互式生成 V2bX 节点配置...${plain}"
echo "(此步使用官方 initconfig.sh 逻辑，按提示填写即可)"
echo ""

generate_config_file <&3

echo '[步骤 3/4] 配置 Caddy...'
setup_caddy_disguise <&3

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
