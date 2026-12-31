# v2bx-caddy-enhanced

V2bX 节点伪装站一键部署。基于 [V2bX-script](https://github.com/wyx2685/V2bX-script)，增加 Web 伪装站：对外是一个普通 HTTPS 网站，VMess/VLESS/Trojan 流量经固定路径转发给 V2bX。

## 做了什么

1. 安装 V2bX（已安装则跳过），交互生成 `/etc/V2bX/config.json`
2. 检测 80/443 端口占用，**自动选择伪装站后端**：
   - 被宝塔面板占用 → 用宝塔自带 Nginx 建站
   - 被 1Panel 占用 → 用 1Panel 自带 OpenResty 建站
   - 空闲或被其他进程占用 → 独立 Caddy
3. 签发证书（DNS 验证 / HTTP 验证 / 已有证书），自动续期并同步到 V2bX 和 Web 服务
4. 端到端验证：服务状态、端口监听、证书、TLS 握手、伪装页

## 使用

在 VPS 的 SSH 终端里以 root 运行。先克隆仓库、检查依赖，再启动向导：

```bash
git clone --depth 1 --branch main https://github.com/llx1233/v2bx-caddy-enhanced.git
cd v2bx-caddy-enhanced
bash v2bx_caddy_install.sh --check    # 只检查依赖，不改任何东西
bash v2bx_caddy_install.sh            # 交互式安装
```

已有克隆时先 `git pull --ff-only`，再运行 `--check`。

其他模式：

```bash
bash v2bx_caddy_install.sh disguise   # 跳过 V2bX 安装，只重新配置伪装站
```

不要用 `curl ... | bash`：向导需要终端交互。单文件模式（只下载入口脚本）会从本仓库拉取依赖，需要能访问 GitHub Raw。

## 向导会问什么

| 步骤 | 内容 | 说明 |
|---|---|---|
| 1 | 是否安装 V2bX | 调用官方 `install.sh` |
| 2 | 面板地址、API Key、节点 ID、协议 | 官方 `initconfig.sh` 的流程 |
| 3 | 伪装域名、传输模式、端口 | 自动检测 80/443 占用并推荐后端；TCP 模式默认 |
| 4 | 证书方式 | 80 被占用时禁用 HTTP 验证 |
| 5 | 确认部署 | 展示完整配置后再动手 |
| 6 | 验证结果 | 任一项失败都会标出 |

自定义 WS 路径（面板里改过默认路径时）在第 3 步填写，多个用空格分隔。

## 传输模式

向导第 3 步选择：

| 模式 | XBoard 节点传输协议 | 流量路径 | 适用 |
|---|---|---|---|
| **TCP + TLS**（推荐） | `tcp` | 客户端 → V2bX（直接 TLS） | 纯 TLS，没有 WebSocket 升级和 HTTP 路径特征 |
| WebSocket + TLS | `ws` | 客户端 → 伪装站 Web 服务（按路径）→ V2bX | 需要 CDN / 不能直连 V2bX 端口时 |

### TCP + TLS

```
客户端 ──TLS──► hk02.lilizy.com:8443 ──► V2bX（自己做 TLS 终止）
浏览器 ──HTTPS─► hk02.lilizy.com:443  ──► 伪装页（不转发任何流量）
```

- XBoard 节点：地址 = 域名，**端口 = V2bX 监听端口**（如 8443），传输协议 `tcp`，TLS 开启。
- 面板只有一个端口字段，客户端连的和 V2bX 听的是**同一个端口**，所以不能用 443（伪装站要占着它）。
- V2bX 必须是 `CertMode: self`（向导会自动切换并交付证书），否则会去抢 80 端口做 HTTP-01 验证。

### WebSocket + TLS

```
客户端 ──HTTPS─► 对外端口（伪装站 Web 服务做 TLS）
                   ├── /ws /xray … → 127.0.0.1:<V2bX 端口>
                   └── 其他路径 → 伪装页
```

- XBoard 节点传输协议 `ws`。V2bX 端口同样来自面板的端口字段；反代目标由向导检测。

## IPv4-only（无 IPv6 出口的机器）

VPS 没有 IPv6 出口时，官方 `initconfig.sh` 生成的 `prefer_ipv4` 策略仍会解析 AAAA 并先尝试 IPv6，每条连接都要先等 `network is unreachable` 再回退 v4，多耗约 200ms。

向导在启动 V2bX 前会检测：**有全局 IPv6 地址 + 默认 v6 路由** 才算有 IPv6；否则自动把 `/etc/V2bX/sing_origin.json` 的 `strategy` 改为 `ipv4_only`（原文件备份为 `.bak.<时间戳>`）。已有 IPv6 的机器不受影响。

手动修复已有部署：

```bash
sed -i 's/"strategy": "prefer_ipv4"/"strategy": "ipv4_only"/g' /etc/V2bX/sing_origin.json
systemctl restart V2bX
```

## 证书

- **DNS 验证**（推荐）：不需要 80 端口。支持 ali / cloudflare / dnspod / godaddy / namecheap / aws 等，凭据保存在 `/etc/v2bx-caddy/acme-dns.conf`（600）。
- **HTTP 验证**：80 端口空闲时可用。
- **已有证书**：填 PEM 证书和私钥路径。

证书存在 `/etc/v2bx-caddy/certs/<域名>/`，由 acme.sh 自动续期，续期后通过 `/etc/v2bx-caddy/reload.sh` 同步到所有登记的目标并重载服务。

V2bX 的 `CertMode` 如果是 `http` 而 80 已被占用，向导会询问是否改为 `self`（备份原配置后修改），由本脚本提供证书文件。否则 V2bX 会反复尝试 HTTP-01 验证并触发 Let's Encrypt 限流。

## 80/443 被面板占用时的处理

- **宝塔**：先用面板 CLI 建站（面板里可见），CLI 版本不兼容时直接写站点配置。站点配置在 `/www/server/panel/vhost/nginx/<域名>.conf`，原配置自动备份。
- **1Panel**：在 `conf.d/` 下写站点配置，网页放在 `www/sites/<域名>/index/`，通过 `docker exec` 让 OpenResty 校验并重载。容器名按镜像名匹配，不依赖默认命名。

两种面板后端都会把 80 端口的访问 301 跳转到对外端口。

## 验证

```bash
systemctl status V2bX caddy        # Caddy 后端
journalctl -u caddy -n 30          # Caddy 日志
openssl s_client -connect 域名:端口 -servername 域名 -brief </dev/null
curl -sI https://域名:端口/         # 不加 -k，确认证书受信任
```

客户端节点参数：地址 = 伪装域名，端口 = 对外端口，TLS 开启，SNI = 伪装域名，传输 = ws。

## 回滚

- Caddy 后端：`systemctl disable --now caddy && rm /etc/systemd/system/caddy.service`
- 宝塔/1Panel：站点配置旁有 `.v2bx-bak.<时间戳>` 备份，恢复后 `nginx -s reload`
- V2bX 配置：`/etc/V2bX/config.json.bak.<时间戳>`

## 文件

```
v2bx_caddy_install.sh   入口：流程编排、交互、验证
module/common.sh        输入、输出、只读探测、伪装页
module/cert.sh          acme.sh 签发、续期钩子、证书交付
module/caddy.sh         独立 Caddy 后端
module/panels.sh        宝塔 / 1Panel 后端
scripts/                官方 V2bX-script（install / initconfig / 管理命令）
```

## License

MIT。V2bX 和 V2bX-script 的版权归属其原作者。
