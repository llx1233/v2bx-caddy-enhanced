# V2bX + Caddy 伪装站一键部署 (增强版)

基于 [V2bX-script](https://github.com/wyx2685/V2bX-script) 的增强版本，新增 **Caddy 反向代理伪装站**功能。

## 特性

- ✅ 一键交互式部署 V2bX + XBoard/V2board 对接
- ✅ 自动安装 Caddy（从 GitHub Releases 下载对应架构二进制）
- ✅ TLS 终止 + HTTP/2/h3 支持
- ✅ 静态 HTML 回落页（伪装正常网站，对抗 GFW 主动探测）
- ✅ VMess/Trojan/VLESS 等路径自动反代到 V2bX
- ✅ systemd 服务管理 + 开机自启
- ✅ Server 头伪装为 nginx（不暴露 Caddy）
- ✅ 兼容交互模式和管道/非交互模式

## 使用方法

### 全新部署

```bash
# SSH 到目标 VPS
ssh root@YOUR_SERVER_IP

# 运行一键脚本
curl -fSL https://raw.githubusercontent.com/llx1233/v2bx-caddy-enhanced/main/v2bx_caddy_install.sh -o v2bx_caddy_install.sh
less v2bx_caddy_install.sh
bash v2bx_caddy_install.sh --check && bash v2bx_caddy_install.sh
```

或克隆后执行：

```bash
git clone https://github.com/llx1233/v2bx-caddy-enhanced.git
cd v2bx-caddy-enhanced
bash v2bx_caddy_install.sh
```

### 仅部署 Caddy 伪装站（已有 V2bX 环境）

```bash
source module/caddy_disguise_module.sh && setup_caddy_disguise
```

## 交互提示说明

脚本会依次询问：

| 步骤 | 问题 | 默认值 |
|---|---|---|
| 1 | 机场网址 | - |
| 2 | 面板 API Key | - |
| 3 | 固定地址/Key? | y/n |
| 4 | 核心类型 (xray/sing/hysteria2) | - |
| 5 | 节点协议 (vmess/vless/ss/...) | - |
| 6 | TLS 配置 + 证书模式 | http/self/dns |
| 7 | **Caddy 域名** | - |
| 8 | **证书路径** | `/etc/V2bX/fullchain.cer` |
| 9 | **私钥路径** | `/etc/V2bX/cert.key` |
| 10 | **对外端口** | `8443` |
| 11 | 确认配置 | y/n |

## 架构图

```
客户端 ──HTTPS──► Caddy (:8443) ──┬── /ws* /xray* ... ──► V2bX (:80, vmess inbound)
                                    └── 其他路径 ──────────► /var/www/html (伪装页)
```

## 注意事项

- Caddy 必须使用 `run` 模式（不能用 `start`，否则 systemd 会杀掉 fork 的后台进程）
- 全局配置需 `auto_https off`（避免抢 80 端口做 HTTP→HTTPS 跳转）
- V2bX 监听端口由面板下发，脚本自动检测当前实际端口作为反代目标
- 证书复用 V2bX 的 ACME 签发结果，无需单独管理

## License

MIT
