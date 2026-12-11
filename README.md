<div align="center">

# EasyNode

**一台 NAT 小鸡，一条命令，一个自动续命的节点。**

专为无公网 IP、无开放端口、低至 64MB/128MB 内存的 NAT VPS 设计的一键 VLESS + WebSocket + Cloudflare Quick Tunnel 部署工具。

![Version](https://img.shields.io/badge/version-v1.3.3-2ea44f?style=flat-square)
![OS](https://img.shields.io/badge/OS-Debian%20%7C%20Ubuntu%20%7C%20Alpine-blue?style=flat-square)
![Arch](https://img.shields.io/badge/Arch-amd64%20%7C%20arm64-informational?style=flat-square)
![Protocol](https://img.shields.io/badge/Core-Xray%20%2B%20cloudflared-orange?style=flat-square)

</div>

---

## 架构原理

隧道由小鸡主动出站建立，**无需公网 IP、无需开放入站端口、无需域名与 TLS 证书**，天然穿透 NAT。

```mermaid
flowchart LR
    C["客户端 (v2rayN / Shadowrocket)"] -->|"直连: *.trycloudflare.com<br/>或 优选 IP/域名 + SNI/Host"| CF["Cloudflare Edge"]
    CF -->|"Quick Tunnel 出站穿透"| CFD["cloudflared (NAT 小鸡)"]
    CFD -->|"127.0.0.1:随机端口"| X["Xray (VLESS + WS)"]
```

---

## 快速开始

在目标机器以 `root` 执行（Alpine 需先 `apk add bash`）：

### 一键部署 / 更新

```bash
curl -fsSL https://raw.githubusercontent.com/se-tang/easynode/main/easynode.sh | bash
```

部署完成后会生成两份可用链接：
- **直连节点**：`/etc/easynode/node.txt`
- **优选节点**：`/etc/easynode/node-opt.txt`（默认使用 `cf.090227.xyz`，详见下方优选用法）

> 重复执行部署脚本**不会**改动 UUID、本地端口与 WS 路径，仅更新组件与隧道。

### 卸载清理

```bash
curl -fsSL https://raw.githubusercontent.com/se-tang/easynode/main/easynode.sh | bash -s -- uninstall
```

将完整移除服务、守护定时器、二进制文件、配置目录及自动创建的 `/swapfile`。

---

## 优选 IP / 优选域名用法

临时隧道域名在 `cloudflared` 重启后会变化，直接套优选 IP 时客户端的 `SNI` 和 `Host` 必须随隧道域名同步更新。

EasyNode 内置了 `easynode-opt-node` 并配置了 **5 分钟定时刷新**（且隧道域名变化时会立即联动刷新）：

```bash
# 指定自定义优选域名或优选 IP（IPv4 / IPv6 均可，会自动记忆）
/usr/local/bin/easynode-opt-node cf.090227.xyz

# 查看最新优选节点链接
cat /etc/easynode/node-opt.txt
```

---

## 核心特性

| 特性 | 说明 |
|:--|:--|
| **零门槛穿透** | 出站建立 Cloudflare Quick Tunnel，免公网 IP、免开端口、免域名证书 |
| **三端自适应** | 支持 Debian / Ubuntu（systemd）与 Alpine（OpenRC），支持 `amd64` / `arm64` |
| **端到端自愈** | `easynode-health` 每分钟校验本地端口与隧道 HTTP 404 状态，假死自动重启恢复 |
| **域名自动同步** | `easynode-watchdog` 每 3 分钟核对最新隧道域名并原子更新 `node.txt` 与 `node-opt.txt` |
| **只恢复不重建** | UUID、监听端口与 WS 路径持久化在 `/etc/easynode/info`，自愈不破坏配置 |
| **小内存友好** | 流式解压 + Direct IO 写盘防 page cache 爆内存，自动创建 Swap 并按内存分挡限流 |

---

## 内存挡位自适应

系统 `MemTotal` 通常比商家标称少 2%–10%（内核与固件占用）。脚本按**下浮 15% 再减 12MB** 的容差自动落挡，为 `xray` 与 `cloudflared` 设置 `GOMEMLIMIT`、`MemoryHigh` 与 `MemoryMax`，防止小鸡 OOM 或长期触发内存回收导致服务假死：

| 标称内存 | Xray (`High / Max`) | Cloudflared (`High / Max`) |
|:--|:--|:--|
| **64 MB** | `32M / 40M` | `36M / 44M` |
| **128 MB** | `48M / 56M` | `52M / 64M` |
| **256 MB** | `72M / 88M` | `80M / 96M` |
| **512 MB** | `96M / 128M` | `80M / 112M` |
| **1 GB+** | `256M / 384M` | `128M / 256M` |

---

## 运维与排障

<details>
<summary>常用状态检查命令</summary>

```bash
# 查看自愈状态（status: ok 表示端到端畅通）
cat /etc/easynode/health.json

# 手动触发一次健康自检
/usr/local/bin/easynode-health

# 查看服务状态（systemd）
systemctl status easynode-xray easynode-cloudflared
systemctl list-timers 'easynode-*'

# 查看服务状态（Alpine OpenRC）
rc-service easynode-xray status
rc-service easynode-cloudflared status
```

</details>

<details>
<summary>常见问题</summary>

1. **节点突然连不上怎么办？**
   先看 `cat /etc/easynode/health.json`。若服务正常但连不上，通常是临时隧道切换了域名，从 `/etc/easynode/node.txt` 或 `/etc/easynode/node-opt.txt` 重新导入最新链接即可。
2. **临时隧道域名能完全固定吗？**
   不能。Quick Tunnel 每次重建会话都会分配新域名；如需永久固定域名，请使用带自有域名的 Cloudflare Named Tunnel。
3. **速度表现如何？**
   流量经 Cloudflare 中转，适合作为备用或轻量节点；配合本地低延迟 CF 优选 IP/域名可明显改善直连体验，上限仍受限于小鸡到 Cloudflare 边缘节点的线路质量。

</details>

---

## 免责声明

本项目仅供学习与网络技术交流使用，请严格遵守当地法律法规及服务商条款，使用所产生的一切后果由使用者自行承担。
